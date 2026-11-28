import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - MetaWebBillingRefreshCadence

/// Meta's browser billing surface is not a public API and applies aggressive
/// anti-abuse controls. Keep dashboard refreshes from repeatedly navigating an
/// authenticated browser-equivalent request while retaining the last reading.
enum MetaWebBillingRefreshCadence {
    static let successfulFetchInterval: TimeInterval = 60 * 60
    static let failedFetchRetryInterval: TimeInterval = 6 * 60 * 60

    static func isDue(
        now: Date,
        lastSuccessfulFetchAt: Date?,
        lastAttemptAt: Date?
    ) -> Bool {
        guard let lastAttemptAt else { return true }

        if let lastSuccessfulFetchAt, lastSuccessfulFetchAt >= lastAttemptAt {
            return now.timeIntervalSince(lastSuccessfulFetchAt) >= successfulFetchInterval
        }

        return now.timeIntervalSince(lastAttemptAt) >= failedFetchRetryInterval
    }
}


// MARK: - MetaWebBillingRefreshCache

actor MetaWebBillingRefreshCache {
    enum FetchDecision {
        case fetch
        case cached(WebBillingReading?)
    }

    private struct PersistedReading: Codable {
        let balance: Double?
        let spend: Double?
        let currency: String
        let periodEnd: Date?

        init(_ reading: WebBillingReading) {
            balance = reading.balance
            spend = reading.spend
            currency = reading.currency
            periodEnd = reading.periodEnd
        }

        var webBillingReading: WebBillingReading {
            WebBillingReading(
                balance: balance,
                spend: spend,
                currency: currency,
                periodEnd: periodEnd
            )
        }
    }

    private struct PersistedState: Codable {
        let sessionFingerprint: String
        var reading: PersistedReading?
        var lastSuccessfulFetchAt: Date?
        var lastAttemptAt: Date?
    }

    static let shared = MetaWebBillingRefreshCache()

    private static let appGroupID = "group.com.chrisizatt.LLMUsageCounter"
    private static let defaultPersistenceKey = "meta.webBillingRefreshCache.v1"

    private let defaults: UserDefaults
    private let persistenceKey: String
    private var state: PersistedState?

    init(
        defaults: UserDefaults? = nil,
        persistenceKey: String = MetaWebBillingRefreshCache.defaultPersistenceKey
    ) {
        self.defaults = defaults
            ?? UserDefaults(suiteName: Self.appGroupID)
            ?? .standard
        self.persistenceKey = persistenceKey
        state = self.defaults.data(forKey: persistenceKey).flatMap {
            try? JSONDecoder().decode(PersistedState.self, from: $0)
        }
    }

    func decision(for cookieHeader: String, now: Date) -> FetchDecision {
        let fingerprint = WebReadingPersistence.fingerprint(for: cookieHeader)
        guard let state, state.sessionFingerprint == fingerprint else {
            return .fetch
        }
        guard !MetaWebBillingRefreshCadence.isDue(
            now: now,
            lastSuccessfulFetchAt: state.lastSuccessfulFetchAt,
            lastAttemptAt: state.lastAttemptAt
        ) else {
            return .fetch
        }
        return .cached(state.reading?.webBillingReading)
    }

    @discardableResult
    func recordResult(
        _ reading: WebBillingReading?,
        for cookieHeader: String,
        now: Date
    ) -> WebBillingReading? {
        let fingerprint = WebReadingPersistence.fingerprint(for: cookieHeader)
        var next = state?.sessionFingerprint == fingerprint
            ? state!
            : PersistedState(
                sessionFingerprint: fingerprint,
                reading: nil,
                lastSuccessfulFetchAt: nil,
                lastAttemptAt: nil
            )

        next.lastAttemptAt = now
        if let reading {
            next.reading = PersistedReading(reading)
            next.lastSuccessfulFetchAt = now
        }
        state = next
        WebReadingPersistence.persist(state, key: persistenceKey, defaults: defaults)

        return reading ?? next.reading?.webBillingReading
    }

    /// Cache partitioning only: this prevents cross-session readings without
    /// persisting the imported cookie header outside Keychain.
}

