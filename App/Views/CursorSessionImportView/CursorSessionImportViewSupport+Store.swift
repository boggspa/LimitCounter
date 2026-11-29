import SwiftUI
import WebKit


// MARK: - ProviderWebSessionStore

extension ProviderWebSessionStore {
    /// The WebKit store an account's importer signs in to.
    static func dataStore(for account: ProviderAccountKey) -> WKWebsiteDataStore {
        guard let identifier = identifier(for: account) else { return .default() }
        return WKWebsiteDataStore(forIdentifier: identifier)
    }

    /// Deletes a removed account's own store, sign-in and all. A primary
    /// account's store is WebKit's default, shared with every other importer,
    /// and is left alone.
    static func removeStore(for account: ProviderAccountKey) async {
        guard let identifier = identifier(for: account) else { return }
        do {
            try await WKWebsiteDataStore.remove(forIdentifier: identifier)
        } catch {
            print("[ProviderWebSessionStore] Could not remove the sign-in store for \(account.rawValue): \(error.localizedDescription)")
        }
    }
}

