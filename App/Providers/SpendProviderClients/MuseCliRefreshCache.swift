import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - MuseCliRefreshCache

actor MuseCliRefreshCache {
    enum FetchDecision {
        case fetch
        case cached(MuseCliSubscriptionReading?)
    }

    private struct PersistedState: Codable {
        var reading: MuseCliSubscriptionReading?
        var lastSuccessfulFetchAt: Date?
        var lastAttemptAt: Date?
    }

    static let shared = MuseCliRefreshCache()

    private static let appGroupID = "group.com.chrisizatt.LLMUsageCounter"
    private static let defaultPersistenceKey = "meta.museCliRefreshCache.v1"

    private let defaults: UserDefaults
    private let persistenceKey: String
    private var state: PersistedState?

    init(
        defaults: UserDefaults? = nil,
        persistenceKey: String = MuseCliRefreshCache.defaultPersistenceKey
    ) {
        self.defaults = defaults
            ?? UserDefaults(suiteName: Self.appGroupID)
            ?? .standard
        self.persistenceKey = persistenceKey
        state = self.defaults.data(forKey: persistenceKey).flatMap {
            try? JSONDecoder().decode(PersistedState.self, from: $0)
        }
    }

    func decision(now: Date, userInitiated: Bool) -> FetchDecision {
        guard let state else { return .fetch }
        guard !MuseCliRefreshCadence.isDue(
            now: now,
            lastSuccessfulFetchAt: state.lastSuccessfulFetchAt,
            lastAttemptAt: state.lastAttemptAt,
            userInitiated: userInitiated
        ) else {
            return .fetch
        }
        return .cached(state.reading)
    }

    @discardableResult
    func recordResult(_ reading: MuseCliSubscriptionReading?, now: Date) -> MuseCliSubscriptionReading? {
        var next = state ?? PersistedState(reading: nil, lastSuccessfulFetchAt: nil, lastAttemptAt: nil)
        next.lastAttemptAt = now
        if let reading {
            next.reading = reading
            next.lastSuccessfulFetchAt = now
        }
        state = next
        if let data = try? JSONEncoder().encode(next) {
            defaults.set(data, forKey: persistenceKey)
        }
        return reading ?? next.reading
    }
}

