import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - MuseCliRefreshCadence

/// The CLI carries no anti-abuse risk, so it refreshes on a normal dashboard
/// cadence rather than the console scrape's hourly cap. The probe still costs
/// a few seconds of process time, so successive refreshes reuse the cache.
enum MuseCliRefreshCadence {
    static let successfulFetchInterval: TimeInterval = 10 * 60
    static let failedFetchRetryInterval: TimeInterval = 30 * 60

    static func isDue(
        now: Date,
        lastSuccessfulFetchAt: Date?,
        lastAttemptAt: Date?,
        userInitiated: Bool = false
    ) -> Bool {
        // A manual refresh always re-probes: the user is asking for now.
        if userInitiated { return true }
        guard let lastAttemptAt else { return true }

        if let lastSuccessfulFetchAt, lastSuccessfulFetchAt >= lastAttemptAt {
            return now.timeIntervalSince(lastSuccessfulFetchAt) >= successfulFetchInterval
        }
        return now.timeIntervalSince(lastAttemptAt) >= failedFetchRetryInterval
    }
}

