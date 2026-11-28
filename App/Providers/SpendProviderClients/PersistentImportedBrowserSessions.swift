import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif

// MARK: - Persistent imported browser sessions


/// Which WebKit store holds an account's browser sign-in.
///
/// A primary account keeps WebKit's default store, where every sign-in made
/// before accounts existed already lives. A secondary account of a provider
/// listed here signs in to a store of its own, so importing it cannot sign the
/// primary out — on Mistral, signing out to switch accounts ended the other
/// account's session on the server. Providers whose background readers render
/// the dashboard with the default store stay off the list until those readers
/// take the account's store too, or a second account would read the first.
enum ProviderWebSessionStore {
    static let providersWithAccountStores: Set<ProviderID> = [.mistral, .kimi]

    /// Stable across launches, derived from the account key; `nil` means
    /// WebKit's default store.
    static func identifier(for account: ProviderAccountKey) -> UUID? {
        guard !account.isPrimary, providersWithAccountStores.contains(account.providerID) else {
            return nil
        }
        let digest = SHA256.hash(data: Data("LimitCounter.webSessionStore.v1|\(account.rawValue)".utf8))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50 // name-based version
        bytes[8] = (bytes[8] & 0x3F) | 0x80 // RFC 4122 variant
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}



#if os(macOS)
#endif

