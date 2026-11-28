import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - MuseSubscriptionRefreshCache

/// Same anti-abuse posture as the billing cache: the usage console is an
/// authenticated browser surface, so live fetches are capped at
/// `MetaWebBillingRefreshCadence` (hourly on success, 6-hourly after a
/// failure) and the last reading is persisted across launches.
actor MuseSubscriptionRefreshCache {
    enum FetchDecision {
        case fetch
        case cached(MuseSubscriptionWebReading?)
    }

    private struct PersistedState: Codable {
        let sessionFingerprint: String
        var reading: MuseSubscriptionWebReading?
        var lastSuccessfulFetchAt: Date?
        var lastAttemptAt: Date?
    }

    static let shared = MuseSubscriptionRefreshCache()

    private static let appGroupID = "group.com.chrisizatt.LLMUsageCounter"
    private static let defaultPersistenceKey = "meta.museSubscriptionRefreshCache.v1"

    private let defaults: UserDefaults
    private let persistenceKey: String
    private var state: PersistedState?

    init(
        defaults: UserDefaults? = nil,
        persistenceKey: String = MuseSubscriptionRefreshCache.defaultPersistenceKey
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
        return .cached(state.reading)
    }

    @discardableResult
    func recordResult(
        _ reading: MuseSubscriptionWebReading?,
        for cookieHeader: String,
        now: Date
    ) -> MuseSubscriptionWebReading? {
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
            next.reading = reading
            next.lastSuccessfulFetchAt = now
        }
        state = next
        WebReadingPersistence.persist(state, key: persistenceKey, defaults: defaults)

        return reading ?? next.reading
    }

    /// Cache partitioning only: this prevents cross-session readings without
    /// persisting the imported cookie header outside Keychain.
}

