import Foundation
import OSLog
import WidgetKit

/// Orchestrates fetching from all configured providers.
/// Writes results to QuotaSnapshotStore and triggers widget reload.
/// Main app only — never compiled into widget target.
// MARK: - SnapshotSignalDetector

/// Runs the reset detector for one provider per sweep and keeps its recent
/// signals on screen for a while.
///
/// The detector itself is pure (`QuotaResetDetector`); this wrapper owns the
/// two pieces of storage around it: the detector state per provider, and the
/// signals it emitted in the last twelve hours, which are replayed into every
/// snapshot so a reset stays visible on the card after the sweep that found
/// it. Confirmed resets also go to the shared ledger.
struct SnapshotSignalDetector {
    private let appGroupID = "group.com.chrisizatt.LLMUsageCounter"
    private let recentSignalsKey = "recentQuotaSignals"
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let signalRetention: TimeInterval = 12 * 60 * 60
    private let detector = QuotaResetDetector()

    private var defaults: UserDefaults {
        UserDefaults(suiteName: appGroupID) ?? .standard
    }

    init() {
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
    }

    @MainActor
    func enrichedSnapshot(from snapshot: QuotaSnapshot, previousSnapshot: QuotaSnapshot?) -> QuotaSnapshot {
        var activeSignals = loadSignals()
        pruneExpiredSignals(&activeSignals, now: snapshot.fetchedAt)

        guard snapshot.fetchState.isHealthy else {
            saveSignals(activeSignals)
            return snapshot.withSignals([])
        }

        let account = snapshot.accountKey
        let stateStore = QuotaResetDetectorStateStore(defaults: defaults)

        // The same slot now holds a different account: a Work meter at 12%
        // replacing a Personal meter at 90% is not a reset, it is a different
        // meter. Start the trail again and drop anything still pending.
        if ProviderAccountFingerprint.indicatesAccountChange(
            previous: previousSnapshot?.accountFingerprint,
            current: snapshot.accountFingerprint
        ) {
            print("[SyncCoordinator] \(account.rawValue) is now a different account; resetting its reset-detector trail")
            stateStore.clear(account: account)
            activeSignals.removeValue(forKey: account.rawValue)
        }

        let outcome = detector.observe(snapshot, state: stateStore.state(for: account))
        stateStore.save(outcome.state, for: account)
        QuotaResetLedgerStore.shared.record(outcome.events)

        merge(outcome.signals, into: &activeSignals, account: account)
        saveSignals(activeSignals)

        let detectedSignals = (activeSignals[account.rawValue] ?? [])
            .sorted { $0.detectedAt > $1.detectedAt }

        // Provider clients attach signals of their own — Devin's stale-cache
        // warning, Gemini's and Claude's plan notices — describing the fetch
        // that produced this snapshot. Replacing the snapshot's signals with
        // the detector's threw all of those away before they ever reached the
        // store. They are deliberately *not* written into the persisted
        // detector store either: it replays what it holds for up to 12 hours,
        // which would keep a provider notice on screen long after the provider
        // stopped reporting it. Union them here instead, so a provider signal
        // lasts exactly as long as the provider keeps emitting it.
        return snapshot.mergingSignals(detectedSignals)
    }

    private func loadSignals() -> [String: [QuotaSignal]] {
        guard let data = defaults.data(forKey: recentSignalsKey),
              let decoded = try? decoder.decode([String: [QuotaSignal]].self, from: data) else {
            return [:]
        }

        return decoded
    }

    private func saveSignals(_ signals: [String: [QuotaSignal]]) {
        guard let data = try? encoder.encode(signals) else { return }
        defaults.set(data, forKey: recentSignalsKey)
    }

    private func pruneExpiredSignals(_ signals: inout [String: [QuotaSignal]], now: Date) {
        for key in signals.keys {
            let filtered = (signals[key] ?? []).filter { now.timeIntervalSince($0.detectedAt) <= signalRetention }
            if filtered.isEmpty {
                signals.removeValue(forKey: key)
            } else {
                signals[key] = filtered
            }
        }
    }

    /// Keep historical events, but require current evidence for banked reset
    /// availability. An empty detector result must retire a spent reset too.
    private func merge(
        _ newSignals: [QuotaSignal],
        into signals: inout [String: [QuotaSignal]],
        account: ProviderAccountKey
    ) {
        let providerKey = account.rawValue
        signals[providerKey] = QuotaResetSignalRetention.merging(
            newSignals,
            with: signals[providerKey] ?? []
        )
    }
}
