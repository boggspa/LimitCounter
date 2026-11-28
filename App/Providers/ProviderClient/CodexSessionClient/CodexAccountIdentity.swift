import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif

// MARK: - Codex Session Client

/// Who a Codex token belongs to, read from the ChatGPT claims the access token
/// carries. `accountID` is the ChatGPT workspace, which everyone in a Team
/// workspace shares; `accountUserID` is the person within it.
// MARK: - CodexAccountIdentity
nonisolated struct CodexAccountIdentity: Equatable, Codable {
    let accountID: String
    let accountUserID: String?
    /// Not part of who the account is: a rotated token has a new expiry.
    var expiresAt: Date?

    init(accountID: String, accountUserID: String?, expiresAt: Date? = nil) {
        self.accountID = accountID
        self.accountUserID = accountUserID
        self.expiresAt = expiresAt
    }

    static func decode(accessToken: String) -> CodexAccountIdentity? {
        let parts = accessToken.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let auth = claims["https://api.openai.com/auth"] as? [String: Any],
              let accountID = nonEmpty(auth["chatgpt_account_id"]) else {
            return nil
        }
        return CodexAccountIdentity(
            accountID: accountID,
            accountUserID: nonEmpty(auth["chatgpt_account_user_id"]),
            expiresAt: (claims["exp"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
        )
    }

    /// The same person in the same workspace. When either side has no
    /// per-person id, only the workspace can be compared.
    func isSameAccount(as other: CodexAccountIdentity) -> Bool {
        guard accountID == other.accountID else { return false }
        guard let mine = accountUserID, let theirs = other.accountUserID else { return true }
        return mine == theirs
    }

    private static func nonEmpty(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}

/// The ChatGPT account each Codex account in the app was granted as. A
/// granted folder is only followed while its `auth.json` still belongs to
/// that account: the Codex desktop app and a bare `codex login` sign in to
/// `~/.codex` whatever `CODEX_HOME` other accounts use, and adopting the new
/// sign-in showed a second account's quota under the first account's name.
enum CodexAccountPin {
    static let accountIDKey = "codexPinnedAccountID"
    static let accountUserIDKey = "codexPinnedAccountUserID"

    /// Pinned fields win. A grant from before pinning is pinned by the token
    /// it stored when it was granted, then by the account id it stored.
    static func pinned(in credential: ProviderCredential) -> CodexAccountIdentity? {
        let fields = credential.extraFields ?? [:]
        if let accountID = fields[accountIDKey], !accountID.isEmpty {
            let userID = fields[accountUserIDKey].flatMap { $0.isEmpty ? nil : $0 }
            return CodexAccountIdentity(accountID: accountID, accountUserID: userID)
        }
        if let token = credential.normalizedAccessToken,
           let identity = CodexAccountIdentity.decode(accessToken: token) {
            return CodexAccountIdentity(accountID: identity.accountID, accountUserID: identity.accountUserID)
        }
        if let accountID = credential.normalizedAccountIdentifier {
            return CodexAccountIdentity(accountID: accountID, accountUserID: nil)
        }
        return nil
    }

    static func isPinned(_ credential: ProviderCredential) -> Bool {
        !(credential.extraFields?[accountIDKey] ?? "").isEmpty
    }

    /// The stored credential with a newer token of the same account, and the
    /// pin written out. The stored token is the account's own fallback once
    /// its folder is signed in to someone else, so it is kept current.
    static func updated(
        _ stored: ProviderCredential,
        accessToken: String,
        identity: CodexAccountIdentity
    ) -> ProviderCredential {
        var fields = stored.extraFields ?? [:]
        fields[accountIDKey] = identity.accountID
        if let userID = identity.accountUserID {
            fields[accountUserIDKey] = userID
        }
        return ProviderCredential(
            accessToken: accessToken,
            accountIdentifier: identity.accountID,
            customEndpoint: stored.customEndpoint,
            extraFields: fields,
            bookmarkData: stored.bookmarkData
        )
    }
}

/// What a Codex account should fetch with.
enum CodexCredentialResolution {
    /// The credential to use. `rotatedToken` is set when the granted folder
    /// holds a newer token of the pinned account than the stored one.
    case use(ProviderCredential, identity: CodexAccountIdentity?, rotatedToken: Bool)
    /// The granted folder is signed in to a different ChatGPT account.
    /// `backup` is the account's own stored token while it is still valid.
    case switched(
        folder: String?,
        pinned: CodexAccountIdentity,
        current: CodexAccountIdentity,
        backup: ProviderCredential?
    )
}

enum CodexSessionCredentialReader {
    /// A stored token this close to expiry is not worth sending.
    static let backupExpiryMargin: TimeInterval = 5 * 60

    static func resolve(
        _ stored: ProviderCredential,
        authFile: CodexSessionCredentialValues?,
        now: Date
    ) -> CodexCredentialResolution {
        let storedIdentity = stored.normalizedAccessToken.flatMap(CodexAccountIdentity.decode(accessToken:))
        guard let authFile else {
            return .use(stored, identity: storedIdentity, rotatedToken: false)
        }

        let fileIdentity = CodexAccountIdentity.decode(accessToken: authFile.accessToken)
            ?? authFile.accountIdentifier.map { CodexAccountIdentity(accountID: $0, accountUserID: nil) }
        let rotated = ProviderCredential(
            accessToken: authFile.accessToken,
            accountIdentifier: fileIdentity?.accountID ?? stored.accountIdentifier,
            customEndpoint: stored.customEndpoint,
            extraFields: stored.extraFields,
            bookmarkData: stored.bookmarkData
        )
        guard let pinned = CodexAccountPin.pinned(in: stored),
              let fileIdentity,
              !fileIdentity.isSameAccount(as: pinned) else {
            return .use(
                rotated,
                identity: fileIdentity,
                rotatedToken: authFile.accessToken != stored.normalizedAccessToken
            )
        }

        var backup: ProviderCredential?
        if let storedIdentity,
           storedIdentity.isSameAccount(as: pinned),
           let expiresAt = storedIdentity.expiresAt,
           expiresAt.timeIntervalSince(now) > backupExpiryMargin {
            backup = ProviderCredential(
                accessToken: stored.accessToken,
                accountIdentifier: storedIdentity.accountID,
                customEndpoint: stored.customEndpoint,
                extraFields: stored.extraFields,
                bookmarkData: stored.bookmarkData
            )
        }
        return .switched(
            folder: stored.normalizedCustomEndpoint,
            pinned: pinned,
            current: fileIdentity,
            backup: backup
        )
    }

    static func readAuthFile(for credentials: ProviderCredential) -> CodexSessionCredentialValues? {
        guard let source = credentials.extraFields?["codexAuthSource"],
              source == "directory" || source == "file",
              let scopedURL = resolvedScopedURL(from: credentials, source: source) else {
            return nil
        }

        let didStartAccessing = scopedURL.startAccessingSecurityScopedResource()
        defer {
            if didStartAccessing {
                scopedURL.stopAccessingSecurityScopedResource()
            }
        }

        let authURL = source == "directory"
            ? scopedURL.appendingPathComponent("auth.json")
            : scopedURL
        guard let data = try? Data(contentsOf: authURL, options: [.mappedIfSafe]),
              data.count <= 2 * 1024 * 1024,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return CodexSessionCredentialParser.parse(json)
    }

    private static func resolvedScopedURL(
        from credentials: ProviderCredential,
        source: String
    ) -> URL? {
        let bookmarkData = credentials.bookmarkData
            ?? credentials.extraFields?["bookmarkData"].flatMap { Data(base64Encoded: $0) }
        if let bookmarkData {
            var isStale = false
            #if os(macOS)
            let options: URL.BookmarkResolutionOptions = [.withSecurityScope]
            #else
            let options: URL.BookmarkResolutionOptions = []
            #endif
            if let url = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: options,
                bookmarkDataIsStale: &isStale
            ) {
                return url
            }
        }

        guard let path = credentials.normalizedCustomEndpoint else { return nil }
        return URL(fileURLWithPath: path, isDirectory: source == "directory")
    }
}

/// Raised when a Codex account's granted folder is signed in to another
/// ChatGPT account and the account has nothing of its own left to show. The
/// coordinator must not keep the previous snapshot: once the folder switched,
/// that snapshot may already be the other account's.
nonisolated struct CodexAccountSwitchedError: LocalizedError {
    let message: String
    var errorDescription: String? { message }
}

/// The last reading each Codex account fetched with a token proven to be its
/// own: meters only, never tokens. It stands in while the account's folder is
/// signed in to someone else, until each window resets.
enum CodexVerifiedReadingCache {
    struct Entry: Codable {
        let snapshot: QuotaSnapshot
        let identity: CodexAccountIdentity
    }

    static func key(for account: ProviderAccountKey) -> String {
        "codex.verifiedReading.v1.\(account.rawValue)"
    }

    static func load(for account: ProviderAccountKey, defaults: UserDefaults) -> Entry? {
        guard let data = defaults.data(forKey: key(for: account)) else { return nil }
        return try? JSONDecoder().decode(Entry.self, from: data)
    }

    static func save(_ snapshot: QuotaSnapshot, identity: CodexAccountIdentity, for account: ProviderAccountKey, defaults: UserDefaults) {
        let entry = Entry(snapshot: snapshot.withSignals([]), identity: identity)
        guard let data = try? JSONEncoder().encode(entry) else { return }
        defaults.set(data, forKey: key(for: account))
    }

    /// The cached reading of `pinned`, with windows that have since reset
    /// dropped, dated to when it was taken. Nil when nothing current is left.
    static func standIn(
        for account: ProviderAccountKey,
        pinned: CodexAccountIdentity,
        now: Date,
        defaults: UserDefaults
    ) -> QuotaSnapshot? {
        guard let entry = load(for: account, defaults: defaults),
              entry.identity.isSameAccount(as: pinned) else {
            return nil
        }
        let cached = entry.snapshot
        let windows = cached.windows.filter { window in
            guard let resetDate = window.resetDate else { return false }
            return resetDate > now
        }
        guard !windows.isEmpty else { return nil }
        return QuotaSnapshot(
            id: cached.id,
            providerID: cached.providerID,
            displayName: cached.displayName,
            planName: cached.planName,
            windows: windows,
            stats: cached.stats,
            balances: cached.balances,
            signals: [],
            events: cached.events,
            analyticsBuckets: cached.analyticsBuckets,
            fetchState: cached.fetchState,
            fetchedAt: cached.fetchedAt,
            resetCredits: cached.resetCredits,
            accountSlot: cached.accountSlot,
            accountLabel: cached.accountLabel,
            accountFingerprint: cached.accountFingerprint
        )
    }
}

/// Which ChatGPT account each Codex account last fetched as, so two accounts
/// in the app that read the same ChatGPT account can say so instead of
/// showing identical meters under two names.
enum CodexAccountIdentityRegistry {
    struct Entry: Codable {
        let identity: CodexAccountIdentity
        let seenAt: Date
    }

    static let key = "codex.accountIdentities.v1"
    /// A removed account stops counting once it has not fetched for this long.
    static let freshness: TimeInterval = 24 * 60 * 60

    static func record(_ identity: CodexAccountIdentity, for account: ProviderAccountKey, now: Date, defaults: UserDefaults) {
        var entries = load(defaults: defaults)
        entries[account.rawValue] = Entry(identity: identity, seenAt: now)
        entries = entries.filter { now.timeIntervalSince($0.value.seenAt) <= freshness }
        guard let data = try? JSONEncoder().encode(entries) else { return }
        defaults.set(data, forKey: key)
    }

    /// Other accounts that recently fetched as `identity`.
    static func accounts(
        matching identity: CodexAccountIdentity,
        excluding account: ProviderAccountKey,
        now: Date,
        defaults: UserDefaults
    ) -> [String] {
        load(defaults: defaults)
            .filter { rawValue, entry in
                rawValue != account.rawValue
                    && now.timeIntervalSince(entry.seenAt) <= freshness
                    && entry.identity.isSameAccount(as: identity)
            }
            .keys
            .sorted()
    }

    private static func load(defaults: UserDefaults) -> [String: Entry] {
        guard let data = defaults.data(forKey: key),
              let entries = try? JSONDecoder().decode([String: Entry].self, from: data) else {
            return [:]
        }
        return entries
    }
}

/// Where a Codex account's rotated token and pin are saved. A protocol, not
/// a stored `@Sendable async` closure: converting the keychain closure under
/// the app's default MainActor isolation handed it a corrupt account key and
/// crashed the first sync that saved a token.
protocol CodexCredentialSaving {
    @MainActor func save(_ credential: ProviderCredential, for account: ProviderAccountKey)
}

/// Writes a rotated token and the pin back over the same grant only: an
/// account re-imported meanwhile keeps its new grant.
struct KeychainCodexCredentialSaver: CodexCredentialSaving {
    @MainActor func save(_ credential: ProviderCredential, for account: ProviderAccountKey) {
        guard let current = KeychainService.shared.credential(for: account),
              current.customEndpoint == credential.customEndpoint,
              let currentPin = CodexAccountPin.pinned(in: current),
              let newPin = CodexAccountPin.pinned(in: credential),
              currentPin.isSameAccount(as: newPin) else {
            return
        }
        if !KeychainService.shared.save(credential, for: account) {
            print("[CodexSessionProvider] Failed to save the rotated Codex session for \(account.rawValue)")
        }
    }
}
