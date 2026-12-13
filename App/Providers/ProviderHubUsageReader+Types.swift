import Foundation
import CryptoKit


/// A Limit Counter account a Provider Hub row can belong to.

// MARK: - ProviderHubUsageRow

/// One request Provider Hub served, as its permanent usage ledger records it.
///
/// The ledger is Hub's own file, written beside `activity.jsonl`: one line per
/// completed request, never rotated, each with a unique request id and the
/// account that served it. A folder account names only a SHA-256 of its config
/// folder, which this app can recompute from the same grant to match accounts.
nonisolated struct ProviderHubUsageRow: Equatable {
    var requestID: String
    var timestamp: Date
    var route: String
    var provider: String
    var accountID: String
    var accountLabel: String
    var accountSource: String
    var folderSHA256: String?
    var tokens: ModelTokenCounts
    var estimated: Bool
}


// MARK: - ProviderHubAccount

/// A Limit Counter account a Provider Hub row can belong to.
nonisolated struct ProviderHubAccount: Equatable {
    var key: ProviderAccountKey
    var label: String
    /// SHA-256 of the account's config folder, for the accounts that have one.
    var folderSHA256: String?
}


// MARK: - ProviderHubBookmarkStore

/// The user-granted access to Provider Hub's state folder, which holds the usage ledger.
enum ProviderHubBookmarkStore {
    private static let defaultsKey = "providerHubUsageLedgerBookmarkData"

    static var hasBookmark: Bool {
        UserDefaults.standard.data(forKey: defaultsKey) != nil
    }

    /// Where Provider Hub keeps its state, so the grant panel can open there.
    static var suggestedStateFolder: URL {
        #if os(macOS)
        let home = FileManager.default.homeDirectoryForCurrentUser
        #else
        let home = URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
        #endif
        let applicationSupport = home
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        return applicationSupport.appendingPathComponent("Provider Hub Preview", isDirectory: true)
    }

    @discardableResult
    static func save(url: URL) -> Bool {
        #if os(macOS)
        do {
            let bookmark = try url.bookmarkData(options: .withSecurityScope, includingResourceValuesForKeys: nil, relativeTo: nil)
            UserDefaults.standard.set(bookmark, forKey: defaultsKey)
            return true
        } catch {
            print("[ProviderHubUsage] Failed to save bookmark for \(url.path): \(error)")
            return false
        }
        #else
        return false
        #endif
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: defaultsKey)
    }

    /// Resolves the saved bookmark and starts security-scoped access. The caller must
    /// invoke the returned closure to release it.
    static func startAccess() -> (url: URL, stop: () -> Void)? {
        guard let bookmark = UserDefaults.standard.data(forKey: defaultsKey) else { return nil }
        #if os(macOS)
        var isStale = false
        guard let url = try? URL(resolvingBookmarkData: bookmark, options: .withSecurityScope,
                                 relativeTo: nil, bookmarkDataIsStale: &isStale) else {
            print("[ProviderHubUsage] Failed to resolve the Provider Hub bookmark; grant it again")
            return nil
        }
        let didStart = url.startAccessingSecurityScopedResource()
        return (url, { if didStart { url.stopAccessingSecurityScopedResource() } })
        #else
        return nil
        #endif
    }
}

