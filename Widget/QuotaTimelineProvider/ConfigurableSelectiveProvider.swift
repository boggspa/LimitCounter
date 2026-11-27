import WidgetKit
import SwiftUI
import AppIntents

// MARK: - Configurable Selective Provider

@available(iOS 16.0, macOS 13.0, *)
public struct SelectQuotaTimelineProvider: AppIntentTimelineProvider {
    private let store = QuotaSnapshotStore.shared

    public func placeholder(in context: Context) -> QuotaWidgetEntry {
        .placeholder
    }

    public func snapshot(for configuration: SelectQuotaIntent, in context: Context) async -> QuotaWidgetEntry {
        let snapshots = store.loadSnapshots()
        let filtered = filteredSnapshots(snapshots, for: configuration)
        return QuotaWidgetEntry(date: .now, snapshots: filtered, allSnapshots: snapshots)
    }

    public func timeline(for configuration: SelectQuotaIntent, in context: Context) async -> Timeline<QuotaWidgetEntry> {
        let snapshots = store.loadSnapshots()
        let filtered = filteredSnapshots(snapshots, for: configuration)
        let entry = QuotaWidgetEntry(date: .now, snapshots: filtered, allSnapshots: snapshots)

        return Timeline(entries: [entry], policy: .after(.now.addingTimeInterval(UsageRefreshCadence.requestedRefreshInterval)))
    }

    private func filteredSnapshots(_ snapshots: [QuotaSnapshot], for configuration: SelectQuotaIntent) -> [QuotaSnapshot] {
        guard let selectedMetrics = configuration.metrics, !selectedMetrics.isEmpty else {
            // Default behavior if nothing selected: show first few providers
            return Array(snapshots.prefix(4))
        }

        var results: [QuotaSnapshot] = []

        for metric in selectedMetrics {
            let components = metric.id.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
            guard components.count >= 2 else { continue }

            let providerID = String(components[0])
            let windowLabel = String(components[1])

            if let snapshot = snapshots.first(where: { $0.accountKey.rawValue == providerID }),
               let targetWindow = snapshot.windows.first(where: { $0.label == windowLabel }) {

                // Create a single-window snapshot for this specific metric
                let synthetic = QuotaSnapshot(
                    id: UUID(), // unique for this widget instance
                    providerID: snapshot.providerID,
                    displayName: snapshot.displayName,
                    planName: snapshot.planName,
                    windows: [targetWindow],
                    stats: [],
                    balances: [],
                    signals: [],
                    fetchState: snapshot.fetchState,
                    fetchedAt: snapshot.fetchedAt,
                    accountSlot: snapshot.accountSlot,
                    accountLabel: snapshot.accountLabel,
                    accountFingerprint: snapshot.accountFingerprint
                )
                results.append(synthetic)
            }
        }

        return results
    }
}

