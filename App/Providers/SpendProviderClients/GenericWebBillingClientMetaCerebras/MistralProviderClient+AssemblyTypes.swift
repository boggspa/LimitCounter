import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - MistralProviderClient (extension)

extension MistralProviderClient {

    struct MeterAssembly {
        let windows: [QuotaWindow]
        let signals: [QuotaSignal]
        let planName: String?
    }
    /// The web reading an account's meters use, and what the card says about
    /// it. A reading from this fetch is used as it is. Otherwise the account's
    /// last reading stands in — a stale tombstone — until its billing period
    /// resets, with a signal naming when it was taken and, when the session
    /// ended, that only a fresh import of this account brings it back.
    struct WebReadingResolution {
        let reading: MistralWebSubscriptionResult?
        /// When `reading` came from the cache, the moment it was taken.
        let staleSince: Date?
        let signals: [QuotaSignal]
        let signedOut: Bool
    }
}
