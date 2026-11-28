import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif

// MARK: - Claude OAuth Token Management

/// Resolved Claude subscription tier, preferably derived from the live OAuth
/// profile and backed by the mirrored keychain metadata when profile lookup
/// is unavailable.
// MARK: - ClaudeOAuthRefreshClient

/// The refresh grant Claude Code uses, kept here but **deliberately not wired
/// up**.
///
/// Limit Counter used to renew the credential itself so the meters survived
/// stretches where the CLI never ran. That shared one refresh-token lineage
/// between two processes, and handing the result back to Claude Code meant
/// writing the CLI's keychain item — which reset its keychain grant and left
/// the CLI asking for the login password on every read. Renewal now belongs
/// to the CLI alone; `ClaudeOAuthTokenManager` only reads.
///
/// What remains is the endpoint, client id and scope set, which were
/// expensive to establish and are covered by tests. Nothing in the app calls
/// `refresh(_:)`, and nothing should without solving the lineage problem
/// first.
nonisolated enum ClaudeOAuthRefreshClient {
    /// Claude Code's public OAuth client id. Reusing it would keep anything we
    /// mint interchangeable with the CLI's own credential.
    static let clientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
    static let tokenEndpoint = URL(string: "https://platform.claude.com/v1/oauth/token")!

    /// The scope set Claude Code signs in with. `user:profile` is the one
    /// `/api/oauth/usage` requires — a token minted without it (as
    /// `claude setup-token` does, which is inference-only) cannot read the
    /// quota meters at all.
    static let scopes = [
        "user:profile",
        "user:inference",
        "user:sessions:claude_code",
        "user:mcp_servers",
        "user:file_upload"
    ]

    enum RefreshError: Error, CustomStringConvertible {
        case noRefreshToken
        case rejected(status: Int)
        case malformedResponse
        case transport(Error)

        var description: String {
            switch self {
            case .noRefreshToken:      return "no refresh token stored"
            case .rejected(let status): return "token endpoint returned HTTP \(status)"
            case .malformedResponse:   return "token endpoint returned an unparseable body"
            case .transport(let error): return "network error: \(error.localizedDescription)"
            }
        }

        /// A rejected refresh token is terminal — retrying cannot fix it, and
        /// the user has to sign in again in Claude Code.
        var isTerminal: Bool {
            switch self {
            case .noRefreshToken: return true
            case .rejected(let status): return status == 400 || status == 401 || status == 403
            case .malformedResponse, .transport: return false
            }
        }

        /// How long to wait before trying again. The token endpoint rate-limits
        /// without sending `Retry-After`, so a 429 gets its own longer pause
        /// rather than the generic transient one.
        var retryDelay: TimeInterval {
            switch self {
            case .rejected(let status) where status == 429: return 15 * 60
            default: return 5 * 60
            }
        }
    }

    static func refresh(_ credentials: ClaudeOAuthCredentials) async throws -> ClaudeOAuthCredentials {
        let request = try refreshRequest(for: credentials)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw RefreshError.transport(error)
        }

        return try Self.credentials(
            fromRefreshResponse: data,
            status: (response as? HTTPURLResponse)?.statusCode ?? 0,
            base: credentials
        )
    }

    static func refreshRequest(for credentials: ClaudeOAuthCredentials) throws -> URLRequest {
        guard let refreshToken = credentials.refreshToken, !refreshToken.isEmpty else {
            throw RefreshError.noRefreshToken
        }

        var request = URLRequest(url: tokenEndpoint, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": clientID,
            "scope": scopes.joined(separator: " ")
        ])
        return request
    }

    static func credentials(
        fromRefreshResponse data: Data,
        status: Int,
        base: ClaudeOAuthCredentials,
        now: Date = Date()
    ) throws -> ClaudeOAuthCredentials {
        guard status == 200 else {
            throw RefreshError.rejected(status: status)
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessToken = json["access_token"] as? String,
              !accessToken.isEmpty,
              let expiresIn = (json["expires_in"] as? NSNumber)?.doubleValue else {
            throw RefreshError.malformedResponse
        }

        // The endpoint omits `refresh_token` when it does not rotate; keeping
        // the existing one then leaves both stores valid.
        let rotated = json["refresh_token"] as? String
        let grantedScopes = (json["scope"] as? String)?
            .split(separator: " ")
            .map(String.init)

        return base.applyingRefreshedTokens(
            accessToken: accessToken,
            refreshToken: rotated ?? base.refreshToken,
            expiresAt: now.addingTimeInterval(expiresIn),
            scopes: grantedScopes
        )
    }
}

/// Resolves Anthropic OAuth access tokens.
///
/// Claude Code owns this credential outright: it mints the eight-hour tokens
/// and it is the only thing that renews them. Limit Counter reads the CLI's
/// keychain item, caches what it finds, and does nothing else. It never writes
/// that item and never runs the refresh grant on the CLI's lineage.
///
/// Both of those used to happen and both broke the CLI. A cross-app write
/// resets the item's keychain grant, after which Claude Code's own
/// `security find-generic-password` — which it runs several times a minute —
/// asks for the login keychain password on every single read. Renewing the
/// shared lineage was the other half of the trap: a rotated refresh token
/// leaves the CLI holding a dead one.
///
/// The price is that the meters go quiet once Claude Code has been idle for
/// longer than a token lifetime. Running the CLI brings them straight back.
enum ClaudeOAuthTokenResolution {
    case token(String)
    case unavailable
    case requiresUserInitiatedRecovery
    /// Claude Code's item is there and current, but macOS will not hand it
    /// to Limit Counter without the user approving the access again.
    case requiresKeychainReapproval
}

/// What a read of Claude Code's item means for the token manager, once the
/// payload has been parsed inside the actor.
nonisolated enum ClaudeCodeKeychainReadResult {
    case credentials(ClaudeOAuthCredentials)
    case needsUserApproval
    case unavailable
}

actor ClaudeOAuthTokenManager {
    static let shared = ClaudeOAuthTokenManager()

    private static let instancesLock = NSLock()
    nonisolated(unsafe) private static var instances: [ProviderAccountKey: ClaudeOAuthTokenManager] = [:]

    /// One manager per account: the read throttle is per keychain item, and
    /// two accounts reading in the same minute are two items.
    static func forAccount(_ account: ProviderAccountKey) -> ClaudeOAuthTokenManager {
        guard !account.isPrimary else { return shared }
        instancesLock.lock()
        defer { instancesLock.unlock() }
        if let existing = instances[account] { return existing }
        let manager = ClaudeOAuthTokenManager()
        instances[account] = manager
        return manager
    }

    /// Read Claude Code's item again once our cached copy is this close to
    /// expiry. The CLI renews a few minutes before its own token lapses, so
    /// looking again inside the last ten minutes usually finds the fresh one.
    private let cacheBuffer: TimeInterval = 10 * 60

    /// A credential inside this window is too close to the edge to hand to a
    /// network call at all.
    private let unusableBuffer: TimeInterval = 60

    /// Background reads are throttled: the dashboard refreshes every 15-60s
    /// and there is nothing to gain from asking securityd that often.
    private var lastSilentAttemptAt: Date?

    private func permittedBudget(_ budget: ClaudeCodeKeychainReadBudget?) -> ClaudeCodeKeychainReadBudget? {
        guard let budget else { return nil }
        if !budget.allowsInteraction {
            let now = Date()
            if let lastSilentAttemptAt, now.timeIntervalSince(lastSilentAttemptAt) < 120 { return nil }
            lastSilentAttemptAt = now
        }
        return budget
    }

    /// Reads Claude Code's item, parses it and refreshes our cache of it.
    private func readFromClaudeCode(
        using budget: ClaudeCodeKeychainReadBudget,
        store: ClaudeKeychainStore
    ) async -> ClaudeCodeKeychainReadResult {
        switch await store.readClaudeCode(using: budget) {
        case .payload(let data, let route, let service):
            guard let credentials = ClaudeKeychainStore.credentials(fromKeychainPayloadData: data) else {
                // Claude Code 2.1.x keeps MCP server sign-ins in the same item;
                // one that holds only those means the CLI itself is signed out.
                ClaudeOAuthLog.info("\(service) (read via \(route.logName)) holds no claude.ai sign-in; start Claude Code and use /login")
                return .unavailable
            }
            if !store.writeBackup(credentials) {
                ClaudeOAuthLog.error("Read Claude Code's credential but could not cache it; the next cycle will read the CLI's item again")
            }
            return .credentials(credentials)
        case .needsUserApproval(let service):
            ClaudeOAuthLog.info("macOS would ask before letting Limit Counter read \(service), and a background refresh never asks; click Refresh and choose Always Allow")
            return .needsUserApproval
        case .unavailable:
            return .unavailable
        }
    }

    /// Returns a usable access token, re-reading Claude Code's item whenever
    /// our cached copy is within `cacheBuffer` of expiry or the CLI has
    /// rewritten its item since we copied it.
    func currentAccessTokenFromKeychain(
        readBudget: ClaudeCodeKeychainReadBudget?,
        store: ClaudeKeychainStore
    ) async -> ClaudeOAuthTokenResolution {
        let cached = store.readBackup()

        // Steady state: the cache still has real time left, so this costs
        // neither cross-app access nor a round trip — unless Claude Code has
        // rewritten its item since we copied it. A `/login` to another
        // account does exactly that, and our copy would otherwise keep
        // reporting the old account until it nears expiry, hours later.
        if let cached, !cached.needsRefresh(buffer: cacheBuffer),
           readBudget == nil || !store.claudeCodeRewroteSinceBackup() {
            return .token(cached.accessToken)
        }

        let recoveryEnabled = readBudget != nil

        if let budget = permittedBudget(readBudget) {
            switch await readFromClaudeCode(using: budget, store: store) {
            case .credentials(let fromCLI):
                if !fromCLI.needsRefresh(buffer: unusableBuffer) {
                    return .token(fromCLI.accessToken)
                }
                // Claude Code's own token has lapsed, so the CLI has not run in
                // over eight hours. Only running it can mint another one.
                ClaudeOAuthLog.info("Claude Code's stored token has expired; only the CLI can renew it — run Claude Code to bring the meters back")
                return .requiresUserInitiatedRecovery
            case .needsUserApproval:
                // The CLI's item is current; ours may still be. Keep sending
                // the cached token while it has life left, and otherwise say
                // what unblocks the read.
                if let cached, !cached.needsRefresh(buffer: unusableBuffer) {
                    return .token(cached.accessToken)
                }
                return .requiresKeychainReapproval
            case .unavailable:
                break
            }
        }

        // No fresh read was available — no grant, or the throttle held us
        // back. A cached token that has not actually expired is still worth
        // sending; the API call will say for certain whether it is dead.
        if let cached, !cached.needsRefresh(buffer: unusableBuffer) {
            return .token(cached.accessToken)
        }

        return recoveryEnabled ? .requiresUserInitiatedRecovery : .unavailable
    }

    /// Recovery path for when the token we sent was rejected mid-flight:
    /// Claude Code may have renewed underneath us since we last cached.
    func accessTokenAfterOAuthFailure(
        rejectedToken: String?,
        reason: String,
        readBudget: ClaudeCodeKeychainReadBudget?,
        store: ClaudeKeychainStore
    ) async -> String? {
        guard let budget = permittedBudget(readBudget),
              case .credentials(let fromCLI) = await readFromClaudeCode(using: budget, store: store),
              fromCLI.accessToken != rejectedToken else {
            return nil
        }
        ClaudeOAuthLog.info("\(reason) — retrying with Claude Code's current keychain token")
        return fromCLI.accessToken
    }

    /// Clears the silent-read throttle so an explicit user action gets a real
    /// attempt rather than being skipped.
    func resetReadThrottle() {
        lastSilentAttemptAt = nil
    }
}

/// Reads local Claude Code transcript metadata and usage snapshots.
/// If an OAuth token is supplied, fetches live 5-hour/7-day quota meters instead.
/// Everything about one Claude account that differs from another: which
/// keychain items hold its token, which caches hold its readings, and which
/// config folder its transcripts live in.
nonisolated struct ClaudeAccountContext {
    let account: ProviderAccountKey
    let configDir: String?
    let keychainStore: ClaudeKeychainStore
    let cache: ClaudeOAuthResponseCache
    let tokenManager: ClaudeOAuthTokenManager
    let scanCoordinator: ClaudeLocalEventScanCoordinator

    init(account: ProviderAccountKey, credentials: ProviderCredential?) {
        self.account = account
        let configDir = credentials?.normalizedCustomEndpoint
        self.configDir = configDir
        let bookmarkData = credentials?.extraFields?["bookmarkData"].flatMap { Data(base64Encoded: $0) }
            ?? credentials?.bookmarkData
        if account.isPrimary, configDir == nil {
            keychainStore = .primary
        } else {
            keychainStore = .forAccount(account, configDir: configDir, bookmarkData: bookmarkData)
        }
        cache = .forAccount(account)
        tokenManager = .forAccount(account)
        scanCoordinator = .forAccount(account)
    }

    /// Runs Claude Code as this account.
    var cliCommand: String {
        ClaudeConfigDirKeychain.cliCommand(forConfigDir: configDir, defaultConfigDir: ClaudeKeychainStore.defaultConfigDir())
    }

    /// Renews this account's sign-in without spending quota.
    var renewCommand: String {
        ClaudeConfigDirKeychain.renewCommand(forConfigDir: configDir, defaultConfigDir: ClaudeKeychainStore.defaultConfigDir())
    }
}
