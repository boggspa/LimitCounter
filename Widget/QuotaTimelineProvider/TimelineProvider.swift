import WidgetKit
import SwiftUI
import AppIntents

// MARK: - Timeline Provider

public struct QuotaTimelineProvider: TimelineProvider {

    private let store = QuotaSnapshotStore.shared
    private let appGroupID = "group.com.chrisizatt.LLMUsageCounter"

    private let includesActivityHistory: Bool

    public init(includesActivityHistory: Bool = false) {
        self.includesActivityHistory = includesActivityHistory
    }

    private func activityHistory(preview: Bool) -> ActivityHeatmapHistory? {
        guard includesActivityHistory, !preview else { return nil }
        var history = ActivityHeatmapHistory.loadForWidget()
        let hidden = Set((UserDefaults(suiteName: appGroupID) ?? .standard).stringArray(forKey: "hiddenProviderIDs") ?? [])
        history.slots.removeAll { hidden.contains($0.host.rawValue) }
        return history
    }

    public func placeholder(in context: Context) -> QuotaWidgetEntry {
        .placeholder
    }

    public func getSnapshot(in context: Context, completion: @escaping (QuotaWidgetEntry) -> Void) {
        let rawSnapshots = context.isPreview ? MockData.allSnapshots : store.loadSnapshots()
        let snapshots = widgetSnapshots(from: rawSnapshots, at: .now)
        completion(QuotaWidgetEntry(date: .now, snapshots: snapshots, allSnapshots: rawSnapshots, heatmapHistory: activityHistory(preview: context.isPreview)))
    }

    public func getTimeline(in context: Context, completion: @escaping (Timeline<QuotaWidgetEntry>) -> Void) {
        let now = Date()
        let rawSnapshots = store.loadSnapshots()
        let snapshots = widgetSnapshots(from: rawSnapshots, at: now)
        let entry = QuotaWidgetEntry(date: now, snapshots: snapshots, allSnapshots: rawSnapshots, heatmapHistory: activityHistory(preview: context.isPreview))

        // Refresh policy: at the next reset date, or at the user-requested widget cadence.
        let nextReset = snapshots
            .flatMap(\.windows)
            .compactMap(\.resetDate)
            .filter { $0 > Date() }
            .min()

        let requestedRefresh = Date().addingTimeInterval(UsageRefreshCadence.requestedRefreshInterval)
        let nextUpdate = min(nextReset ?? requestedRefresh, requestedRefresh)

        let timeline = Timeline(entries: [entry], policy: .after(nextUpdate))
        completion(timeline)
    }

    private func widgetSnapshots(from snapshots: [QuotaSnapshot], at date: Date) -> [QuotaSnapshot] {
        let visible = filteredSnapshots(snapshots)

        // Find special cases like Codex (usage + telemetry are shown together in one card)
        let usageSnapshot = visible.first(where: { $0.providerID == .openai && $0.isPrimaryAccount })
        let telemetrySnapshot = visible.first(where: { $0.providerID == .codexTelemetry })

        var items: [QuotaSnapshot] = []
        var consumed = Set<ProviderAccountKey>()

        // If usage is visible, show it and keep telemetry attached to it (rather than as a separate card).
        if let usage = usageSnapshot {
            items.append(usage)
            consumed.insert(usage.accountKey)
            if let telemetrySnapshot {
                consumed.insert(telemetrySnapshot.accountKey)
            }
        }

        // One card per account, not per provider: a second Claude account is
        // its own card, right after the first.
        for snap in visible where !consumed.contains(snap.accountKey) && snap.providerID != .codexTelemetry {
            items.append(snap)
            consumed.insert(snap.accountKey)
        }

        let accountRecords = ProviderAccountRegistry.nonisolatedRecords()
        let ordered = items.sorted { lhs, rhs in
            let lhsRank = ProviderCardOrderStore.nonisolatedRank(for: lhs.providerID)
            let rhsRank = ProviderCardOrderStore.nonisolatedRank(for: rhs.providerID)
            if lhsRank == rhsRank {
                return ProviderAccountRegistry.rank(for: lhs.accountKey, in: accountRecords)
                    < ProviderAccountRegistry.rank(for: rhs.accountKey, in: accountRecords)
            }
            return lhsRank < rhsRank
        }

        guard ordered.count > 1 else { return ordered }

        let refreshBucket = max(Int(date.timeIntervalSinceReferenceDate / 900), 0)
        let offset = refreshBucket % ordered.count
        return Array(ordered[offset...]) + Array(ordered[..<offset])
    }

    /// Local Codex telemetry belongs to the primary account's folder. A
    /// rotating widget must not attach it to a secondary Codex account.
    static func telemetrySnapshot(for snapshot: QuotaSnapshot, from snapshots: [QuotaSnapshot]) -> QuotaSnapshot? {
        guard snapshot.providerID == .openai, snapshot.isPrimaryAccount else { return nil }
        return snapshots.first { $0.providerID == .codexTelemetry && $0.isPrimaryAccount }
    }

    private func filteredSnapshots(_ snapshots: [QuotaSnapshot]) -> [QuotaSnapshot] {
        let defaults = UserDefaults(suiteName: appGroupID) ?? .standard
        let stored = defaults.array(forKey: "hiddenProviderIDs") as? [String] ?? []
        let hidden = Set(stored.compactMap(ProviderID.init(rawValue:)))
        var visible = snapshots.filter { !hidden.contains($0.providerID) }

        // The Codex telemetry card is not meant to surface independently in the widget.
        // Keep it paired with usage only, matching dashboard behavior.
        if !visible.contains(where: { $0.providerID == .openai }) {
            visible.removeAll { $0.providerID == .codexTelemetry }
        }

        return visible
    }
}

