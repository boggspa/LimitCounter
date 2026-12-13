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
nonisolated extension ClaudeKeychainStore {

    static func modificationDate(service: String) -> Date? {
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
    static func read(service: String, route: ClaudeCodeKeychainReadRoute) async -> Data? {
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
    func readPlaintextFallbackData() -> Data? {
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
    /// One `SecItemCopyMatching` for the item's data. A non-interactive read
    /// fails with `errSecInteractionNotAllowed` where macOS would have asked.
    static func readData(service: String, account: String = ClaudeKeychainStore.account, interactive: Bool) -> Data? {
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
    static func addBackup(attributes: [String: Any], data: Data) -> Bool {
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
