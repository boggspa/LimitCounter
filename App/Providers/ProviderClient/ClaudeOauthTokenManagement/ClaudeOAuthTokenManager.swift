import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - ClaudeOAuthTokenManager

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
            return .token(ClaudeQuotaCredential(cached))
        }

        let recoveryEnabled = readBudget != nil

        if let budget = permittedBudget(readBudget) {
            switch await readFromClaudeCode(using: budget, store: store) {
            case .credentials(let fromCLI):
                if !fromCLI.needsRefresh(buffer: unusableBuffer) {
                    return .token(ClaudeQuotaCredential(fromCLI))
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
                    return .token(ClaudeQuotaCredential(cached))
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
            return .token(ClaudeQuotaCredential(cached))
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
    ) async -> ClaudeQuotaCredential? {
        guard let budget = permittedBudget(readBudget),
              case .credentials(let fromCLI) = await readFromClaudeCode(using: budget, store: store),
              fromCLI.accessToken != rejectedToken else {
            return nil
        }
        ClaudeOAuthLog.info("\(reason) — retrying with Claude Code's current keychain token")
        return ClaudeQuotaCredential(fromCLI)
    }

    /// Clears the silent-read throttle so an explicit user action gets a real
    /// attempt rather than being skipped.
    func resetReadThrottle() {
        lastSilentAttemptAt = nil
    }
}

