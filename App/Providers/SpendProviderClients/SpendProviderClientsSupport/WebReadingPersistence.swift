import Foundation

// MARK: - Web Reading Persistence Support

/// Persistence helpers shared by the web-billing refresh caches
/// (`MetaWebBillingRefreshCache`, `MuseSubscriptionRefreshCache`).
enum WebReadingPersistence {
    static func persist(_ state: (some Encodable)?, key: String, defaults: UserDefaults) {
        guard let state, let data = try? JSONEncoder().encode(state) else { return }
        defaults.set(data, forKey: key)
    }

    /// Cache partitioning only: this prevents cross-session readings without
    /// persisting the imported cookie header outside Keychain.
    /// FNV-1a 64-bit, rendered hex.
    static func fingerprint(for value: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return String(hash, radix: 16)
    }
}
