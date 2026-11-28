import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - ClaudeKeychainStore

/// Reads the two keychain entries one Claude account treats as token stores:
///   1. Claude Code CLI's own entry for that account's config folder
///   2. Our backup entry for that account (service "...ClaudeOAuthMirror",
///      suffixed with the slot for secondary accounts)
///
/// Limit Counter only ever *reads* entry 1, and only writes entry 2. That
/// asymmetry is load-bearing: a cross-app write to Claude Code's item resets
/// its keychain grant, and the CLI reads that item by shelling out to
/// `security find-generic-password` several times a minute — so every one of
/// those reads then puts up a "security wants to access key" password prompt
/// until the user runs /login and the CLI recreates the item.
///
/// Entry 1 is read the way Claude Code reads it, through `/usr/bin/security`,
/// whenever the item's access list proves that is prompt-free — which it is
/// for anything Claude Code wrote. Every other read is flagged so that macOS
/// fails it rather than asking, except the last-resort in-process read of an
/// explicit refresh, which is the one place a prompt is welcome. See
/// `ClaudeCodeKeychainReadPlanner`.
nonisolated struct ClaudeKeychainStore {
    static let claudeCodeService = ClaudeConfigDirKeychain.baseService
    static let backupService = "com.chrisizatt.LLMUsageCounter.ClaudeOAuthMirror"

    /// Claude Code item names to try, best guess first.
    let cliServices: [String]
    let backupService: String
    /// The CLI's plaintext fallback (`<config dir>/.credentials.json`), which
    /// it writes only when its keychain write fails. Read as a last resort.
    let plaintextFallbackURL: URL?
    let bookmarkData: Data?

    /// The primary account with no custom folder: exactly the store every
    /// earlier build used.
    static let primary = ClaudeKeychainStore(
        cliServices: [claudeCodeService],
        backupService: backupService,
        plaintextFallbackURL: nil,
        bookmarkData: nil
    )

    static func forAccount(
        _ account: ProviderAccountKey,
        configDir: String?,
        bookmarkData: Data?
    ) -> ClaudeKeychainStore {
        let defaultDir = defaultConfigDir()
        let candidates = ClaudeConfigDirKeychain.serviceNameCandidates(
            forConfigDir: configDir,
            defaultConfigDir: defaultDir
        )
        let resolvedDir = (configDir?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 }
        return ClaudeKeychainStore(
            cliServices: candidates,
            backupService: account.isPrimary ? backupService : "\(backupService).\(account.slot)",
            plaintextFallbackURL: resolvedDir.map { URL(fileURLWithPath: $0).appendingPathComponent(".credentials.json") },
            bookmarkData: bookmarkData
        )
    }

    static func defaultConfigDir() -> String {
        ClaudeConfigDirKeychain.realHomeDirectory() + "/.claude"
    }

    private static var account: String { NSUserName() }

    /// Our own item, read silently. It was written by this app, so a silent
    /// read works — unless a differently signed build (a development build
    /// beside the installed one) wrote it, in which case it reads as absent
    /// and `writeBackup` replaces it rather than letting macOS ask.
    func readBackup() -> ClaudeOAuthCredentials? {
        guard let data = Self.readData(service: backupService, interactive: false) else { return nil }
        return Self.credentials(fromKeychainPayloadData: data)
    }

    /// Whether Claude Code has rewritten its item since `writeBackup` last
    /// copied it — the only place our item is written.
    ///
    /// Only the two items' modification dates are read. Attributes carry no
    /// secret, so this needs no grant on the CLI's item, cannot prompt, and
    /// leaves the read budget for the credential itself.
    func claudeCodeRewroteSinceBackup() -> Bool {
        ClaudeConfigDirKeychain.claudeCodeRewroteItem(
            claudeCodeModifiedAt: cliServices.lazy.compactMap { Self.modificationDate(service: $0) }.first,
            copyModifiedAt: Self.modificationDate(service: backupService)
        )
    }

    private static func modificationDate(service: String) -> Date? {
        var query: [String: Any] = [
            kSecClass as String:            kSecClassGenericPassword,
            kSecAttrService as String:      service,
            kSecAttrAccount as String:      account,
            kSecReturnAttributes as String: true,
            kSecMatchLimit as String:       kSecMatchLimitOne
        ]
        ClaudeCodeKeychainNoUIQuery.apply(to: &query)
        var item: AnyObject?
        guard SecItemCopyMatching(query as CFDictionary, &item) == errSecSuccess,
              let attributes = item as? [String: Any] else {
            return nil
        }
        return attributes[kSecAttrModificationDate as String] as? Date
    }

    /// Reads Claude Code's current credential payload.
    ///
    /// The mirror is nothing more than a cache of what the CLI last held; it
    /// spares us a cross-app read on every dashboard tick. Claude Code mints
    /// and renews the credential and stays its only writer, so once the cache
    /// nears expiry the only way forward is to read the CLI's item again.
    ///
    /// Each candidate item name is inspected before it is read, so a name
    /// that does not exist costs nothing the user can see, and a name that
    /// does is read by the first route that cannot prompt. A background cycle
    /// that finds the item but no silent route reports that instead of
    /// asking; an explicit refresh may ask, as the last resort.
    func readClaudeCode(using readBudget: ClaudeCodeKeychainReadBudget) async -> ClaudeCodeKeychainReadOutcome {
        guard readBudget.claimRead() else { return .unavailable }

        var foundButUnread: String?
        for service in cliServices {
            let access: ClaudeCodeKeychainItemAccess
            switch ClaudeCodeKeychainAccessInspector.inspect(service: service, account: Self.account) {
            case .notFound:
                continue
            case .failed(let status):
                let detail = SecCopyErrorMessageString(status, nil) as String? ?? "Unknown Keychain error"
                ClaudeOAuthLog.info("Could not look up Claude Code's keychain item \(service): OSStatus \(status) (\(detail))")
                continue
            case .found(let inspected):
                access = inspected
            }

            let routes = ClaudeCodeKeychainReadPlanner.routes(
                for: access,
                allowsInteraction: readBudget.allowsInteraction
            )
            let plan = routes.isEmpty
                ? "no route that cannot prompt; leaving it until the next Refresh"
                : "trying " + routes.map { $0.logName }.joined(separator: ", then ")
            ClaudeOAuthLog.info("Claude Code's keychain item \(service): security tool \(access.securityTool), this app \(access.thisApp); \(plan)")
            for route in routes {
                if let data = await Self.read(service: service, route: route) {
                    return .payload(data, via: route, service: service)
                }
            }
            foundButUnread = service
        }

        if let data = readPlaintextFallbackData() {
            return .payload(data, via: .plaintextFile, service: plaintextFallbackURL?.path ?? "")
        }
        if let service = foundButUnread {
            return .needsUserApproval(service: service)
        }
        return .unavailable
    }

    private static func read(service: String, route: ClaudeCodeKeychainReadRoute) async -> Data? {
        switch route {
        case .securityTool:
            switch await ClaudeCodeSecurityToolReader.read(service: service, account: account) {
            case .payload(let data):
                return data
            case .itemNotFound:
                ClaudeOAuthLog.info("\(ClaudeCodeSecurityToolReader.executablePath) found no item named \(service) for this user")
                return nil
            case .failed(let reason):
                ClaudeOAuthLog.error("Reading \(service) through the security tool failed: \(reason)")
                return nil
            }
        case .inProcessSilent:
            return readData(service: service, interactive: false)
        case .inProcessInteractive:
            return readData(service: service, interactive: true)
        case .plaintextFile:
            return nil
        }
    }

    /// `<config dir>/.credentials.json`, the CLI's own plaintext fallback. Only
    /// reachable inside the folder grant the user gave this account.
    private func readPlaintextFallbackData() -> Data? {
        guard let fileURL = plaintextFallbackURL else { return nil }
        var scopedURL: URL?
        if let bookmarkData {
            var isStale = false
            #if os(macOS)
            let options: URL.BookmarkResolutionOptions = [.withSecurityScope]
            #else
            let options: URL.BookmarkResolutionOptions = []
            #endif
            scopedURL = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: options,
                relativeTo: nil,
                bookmarkDataIsStale: &isStale
            )
        }
        let didStart = scopedURL?.startAccessingSecurityScopedResource() ?? false
        defer { if didStart { scopedURL?.stopAccessingSecurityScopedResource() } }
        let resolvedURL = scopedURL.map { $0.appendingPathComponent(".credentials.json") } ?? fileURL
        guard let data = try? Data(contentsOf: resolvedURL),
              data.count <= 64 * 1024,
              (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] != nil else {
            return nil
        }
        return data
    }

    static func credentials(fromKeychainPayloadData data: Data) -> ClaudeOAuthCredentials? {
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return credentials(fromKeychainPayload: json)
    }

    private static func credentials(fromKeychainPayload json: [String: Any]) -> ClaudeOAuthCredentials? {
        guard let oauth = json["claudeAiOauth"] as? [String: Any],
              let token = oauth["accessToken"] as? String,
              !token.isEmpty else {
            return nil
        }
        return ClaudeOAuthCredentials(
            accessToken: token,
            refreshToken: oauth["refreshToken"] as? String,
            expiresAtMillis: (oauth["expiresAt"] as? NSNumber)?.doubleValue,
            scopes: (oauth["scopes"] as? [String]) ?? [],
            rawOAuthDict: oauth
        )
    }

    /// One `SecItemCopyMatching` for the item's data. A non-interactive read
    /// fails with `errSecInteractionNotAllowed` where macOS would have asked.
    private static func readData(service: String, interactive: Bool) -> Data? {
        var query: [String: Any] = [
            kSecClass as String:       kSecClassGenericPassword,
            kSecAttrService as String: service,
            kSecAttrAccount as String: account,
            kSecReturnData as String:  true,
            kSecMatchLimit as String:  kSecMatchLimitOne
        ]
        if !interactive {
            ClaudeCodeKeychainNoUIQuery.apply(to: &query)
        }
        var item: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &item)
        guard status == errSecSuccess else {
            if status != errSecItemNotFound {
                let detail = SecCopyErrorMessageString(status, nil) as String? ?? "Unknown Keychain error"
                ClaudeOAuthLog.info("\(interactive ? "Interactive" : "Silent") read of \(service) failed: OSStatus \(status) (\(detail))")
            }
            return nil
        }
        return item as? Data
    }

    /// Writes the credential to **our own** mirror item, dropping the refresh
    /// token on the way in. Returns true on success.
    ///
    /// Two deliberate restrictions are baked into the signature:
    ///
    /// * The service is not a parameter. Limit Counter must never write
    ///   Claude Code's item: a cross-app write resets that item's keychain
    ///   grant, and the CLI — which shells out to `security
    ///   find-generic-password` several times a minute — then has to ask for
    ///   the login keychain password on every one of those reads.
    /// * The refresh token is stripped. Claude Code owns renewal, so a second
    ///   copy of the long-lived secret buys nothing and would give a future
    ///   code path something to renew with, which is how the two copies of
    ///   the lineage started fighting in the first place.
    ///
    /// The write never prompts either: if macOS would ask before letting this
    /// build update an item another build of the app wrote, the item is
    /// replaced instead.
    @discardableResult
    func writeBackup(_ creds: ClaudeOAuthCredentials) -> Bool {
        let payload: [String: Any] = ["claudeAiOauth": creds.mirrorPayload]
        guard let data = try? JSONSerialization.data(withJSONObject: payload) else {
            print("[ClaudeKeychainStore] Failed to serialize the credential mirror")
            return false
        }

        let itemQuery: [String: Any] = [
            kSecClass as String:       kSecClassGenericPassword,
            kSecAttrService as String: backupService,
            kSecAttrAccount as String: Self.account
        ]
        var silentQuery = itemQuery
        ClaudeCodeKeychainNoUIQuery.apply(to: &silentQuery)

        // Try update first; if the item doesn't exist, add it.
        let updateStatus = SecItemUpdate(silentQuery as CFDictionary, [kSecValueData: data] as CFDictionary)
        if updateStatus == errSecSuccess {
            return true
        }
        if updateStatus == errSecInteractionNotAllowed || updateStatus == errSecAuthFailed {
            // Another build of this app owns the item. Replace it; deleting
            // needs no decrypt grant and therefore never asks.
            print("[ClaudeKeychainStore] The mirror belongs to a differently signed build; replacing it")
            let deleteStatus = SecItemDelete(silentQuery as CFDictionary)
            if deleteStatus != errSecSuccess && deleteStatus != errSecItemNotFound {
                let detail = SecCopyErrorMessageString(deleteStatus, nil) as String? ?? "Unknown Keychain error"
                print("[ClaudeKeychainStore] SecItemDelete for the mirror failed: OSStatus \(deleteStatus) (\(detail))")
                return false
            }
            return Self.addBackup(attributes: itemQuery, data: data)
        }
        if updateStatus == errSecItemNotFound {
            return Self.addBackup(attributes: itemQuery, data: data)
        }
        let detail = SecCopyErrorMessageString(updateStatus, nil) as String? ?? "Unknown Keychain error"
        print("[ClaudeKeychainStore] SecItemUpdate for the mirror failed: OSStatus \(updateStatus) (\(detail))")
        return false
    }

    private static func addBackup(attributes: [String: Any], data: Data) -> Bool {
        var addQuery = attributes
        addQuery[kSecValueData as String] = data
        addQuery[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlock
        let addStatus = SecItemAdd(addQuery as CFDictionary, nil)
        guard addStatus == errSecSuccess else {
            let detail = SecCopyErrorMessageString(addStatus, nil) as String? ?? "Unknown Keychain error"
            print("[ClaudeKeychainStore] SecItemAdd for the mirror failed: OSStatus \(addStatus) (\(detail))")
            return false
        }
        return true
    }
}

