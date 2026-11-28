import WidgetKit
import SwiftUI
import AppIntents


// MARK: - SelectQuotaTrioRowBuilder

/// Builds `SelectQuotaTrioMeterRow` items from the user's selected metric
/// IDs. The ID format mirrors `SelectQuotaTimelineProvider.filteredSnapshots`
/// (`"<accountKey>:<windowLabel>"`) so the existing `QuotaWindowEntity`
/// picker continues to work unchanged.
enum SelectQuotaTrioRowBuilder {
    /// Hard cap: this widget renders exactly 3 rows. Anything the user
    /// picks beyond that is silently dropped (matches how the 2-meter
    /// variant truncates with `prefix(2)`).
    static let maxRows = 3

    static func rows(
        from snapshots: [QuotaSnapshot],
        selectedMetricIDs: [String]?,
        at date: Date
    ) -> [SelectQuotaTrioMeterRow] {
        var built: [SelectQuotaTrioMeterRow] = []

        if let selectedMetricIDs, !selectedMetricIDs.isEmpty {
            // Honour the user's explicit selection, in the order they
            // chose them.
            for metricID in selectedMetricIDs {
                guard built.count < maxRows else { break }
                let parts = metricID.split(separator: ":", maxSplits: 1, omittingEmptySubsequences: false)
                guard parts.count == 2 else { continue }
                let providerRaw = String(parts[0])
                let windowLabel = String(parts[1])
                guard let snapshot = snapshots.first(where: { $0.accountKey.rawValue == providerRaw }),
                      let window = snapshot.windows.first(where: { $0.label == windowLabel }) else {
                    continue
                }
                built.append(row(snapshot: snapshot, window: window, at: date))
            }
        } else {
            // Sensible fallback: first 3 summary windows across visible
            // providers, so the widget shows something coherent before
            // the user opens the configuration sheet.
            for snapshot in snapshots {
                for window in snapshot.summaryWindows {
                    guard built.count < maxRows else { break }
                    built.append(row(snapshot: snapshot, window: window, at: date))
                }
                if built.count >= maxRows { break }
            }
        }

        return built
    }

    private static func row(snapshot: QuotaSnapshot, window: QuotaWindow, at date: Date) -> SelectQuotaTrioMeterRow {
        SelectQuotaTrioMeterRow(
            id: "\(snapshot.accountKey.rawValue):\(window.label)",
            providerID: snapshot.providerID,
            title: snapshot.accountBadgeText.map { "\($0) · \(window.label)" } ?? window.label,
            valueText: window.leadingValueText,
            fraction: window.fractionUsed,
            accentHex: snapshot.providerID.accentColorHex,
            resetDate: window.resetDate,
            hasExplicitLimit: window.hasExplicitLimit,
            pace: window.pace(providerID: snapshot.providerID, at: date),
            segmentCount: window.segmentCount(for: snapshot.providerID)
        )
    }
}

