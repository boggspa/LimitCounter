import Combine
import Foundation

// MARK: - Persistence

/// Detector state per provider, kept in the app group so a relaunch does not
/// forget which drops are pending or which windows are cooling down.
public struct QuotaResetDetectorStateStore {
    private let defaults: UserDefaults
    private let key: String
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(defaults: UserDefaults, key: String = "quotaResetDetector.state.v1") {
        self.defaults = defaults
        self.key = key
        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
    }

    public func state(for providerID: ProviderID) -> QuotaResetDetector.ProviderState? {
        state(for: .primary(providerID))
    }

    public func save(_ state: QuotaResetDetector.ProviderState, for providerID: ProviderID) {
        save(state, for: .primary(providerID))
    }

    /// Detector state is per account: the primary account keeps the key the
    /// provider always had, so nothing pending is forgotten on upgrade.
    public func state(for account: ProviderAccountKey) -> QuotaResetDetector.ProviderState? {
        loadAll()[account.rawValue]
    }

    public func save(_ state: QuotaResetDetector.ProviderState, for account: ProviderAccountKey) {
        var all = loadAll()
        all[account.rawValue] = state
        guard let data = try? encoder.encode(all) else { return }
        defaults.set(data, forKey: key)
    }

    /// Forgets one account's trail. Used when the slot changes hands: the new
    /// account's first reading must be a baseline, never a "drop".
    public func clear(account: ProviderAccountKey) {
        var all = loadAll()
        guard all.removeValue(forKey: account.rawValue) != nil else { return }
        guard let data = try? encoder.encode(all) else { return }
        defaults.set(data, forKey: key)
    }

    public func clear() {
        defaults.removeObject(forKey: key)
    }

    private func loadAll() -> [String: QuotaResetDetector.ProviderState] {
        guard let data = defaults.data(forKey: key),
              let decoded = try? decoder.decode([String: QuotaResetDetector.ProviderState].self, from: data) else {
            return [:]
        }
        return decoded
    }
}

/// Rolling ledger of confirmed resets, shared by the dashboard tally and the
/// provider detail view.
@MainActor
public final class QuotaResetLedgerStore: ObservableObject {
    public static let shared = QuotaResetLedgerStore()

    @Published public private(set) var events: [QuotaResetEvent] = []

    private let defaults: UserDefaults
    private let key: String
    private let retention: TimeInterval
    private let maxEntries: Int
    private let encoder: JSONEncoder
    private let decoder: JSONDecoder

    public init(
        defaults: UserDefaults? = nil,
        key: String = "quotaResetLedger.v1",
        retention: TimeInterval = 60 * 24 * 60 * 60,
        maxEntries: Int = 400
    ) {
        self.defaults = defaults
            ?? UserDefaults(suiteName: "group.com.chrisizatt.LLMUsageCounter")
            ?? .standard
        self.key = key
        self.retention = retention
        self.maxEntries = maxEntries
        encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        events = load()
    }

    public func record(_ newEvents: [QuotaResetEvent], now: Date = Date()) {
        guard !newEvents.isEmpty else { return }
        var merged = events
        var ids = Set(merged.map(\.id))
        for event in newEvents where ids.insert(event.id).inserted {
            merged.append(event)
        }
        let cutoff = now.addingTimeInterval(-retention)
        merged = Array(
            merged
                .filter { $0.occurredAt >= cutoff }
                .sorted { $0.occurredAt > $1.occurredAt }
                .prefix(maxEntries)
        )
        guard merged != events else { return }
        events = merged
        if let data = try? encoder.encode(merged) {
            defaults.set(data, forKey: key)
        }
    }

    /// Every account of the provider.
    public func events(for providerID: ProviderID) -> [QuotaResetEvent] {
        events.filter { $0.providerID == providerID }
    }

    public func events(for account: ProviderAccountKey) -> [QuotaResetEvent] {
        events.filter { $0.accountKey == account }
    }

    /// Resets the user did not schedule or trigger, per provider, since `since`.
    public func independentResetCounts(since: Date) -> [ProviderID: Int] {
        Dictionary(
            grouping: events.filter { $0.occurredAt >= since && $0.kind.isIndependentReset },
            by: \.providerID
        )
        .mapValues { $0.count }
    }

    private func load() -> [QuotaResetEvent] {
        guard let data = defaults.data(forKey: key),
              let decoded = try? decoder.decode([QuotaResetEvent].self, from: data) else {
            return []
        }
        return decoded.sorted { $0.occurredAt > $1.occurredAt }
    }
}
