import WidgetKit
import SwiftUI
import AppIntents

#if os(iOS)
// MARK: - Widget Entry View (dispatcher)

extension QuotaWidgetEntryView {

    struct LockScreenMetric: Identifiable {
        let id: String
        let snapshot: QuotaSnapshot
        let window: QuotaWindow
    }
    var lockScreenMetrics: [LockScreenMetric] {
        entry.snapshots.flatMap { snapshot in
            snapshot.summaryWindows.map { window in
                LockScreenMetric(
                    id: "\(snapshot.accountKey.rawValue)-\(window.id.uuidString)",
                    snapshot: snapshot,
                    window: window
                )
            }
        }
    }
    func lockScreenMeterRow(_ metric: LockScreenMetric) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(compactLockScreenLabel(for: metric))
                    .font(.system(size: 10, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)

                Spacer(minLength: 4)

                if let resetText = QuotaWindowFormatting.compactResetText(for: metric.window) {
                    Text(resetText)
                        .font(.system(size: 8, weight: .medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                        .minimumScaleFactor(0.7)
                }

                Text(metric.window.leadingValueText)
                    .font(.system(size: 10, weight: .bold))
                    .lineLimit(1)
                    .monospacedDigit()
            }

            if metric.window.hasExplicitLimit {
                QuotaProgressBar(
                    fraction: metric.window.fractionUsed,
                    accentColor: Color(hex: metric.snapshot.providerID.accentColorHex),
                    height: 3,
                    pace: metric.window.pace(providerID: metric.snapshot.providerID),
                    segmentCount: metric.window.segmentCount(for: metric.snapshot.providerID)
                )
            }
        }
    }
    func lockScreenTitle(for metrics: [LockScreenMetric]) -> String {
        let accounts = Set(metrics.map(\.snapshot.accountKey))
        guard accounts.count == 1, let first = metrics.first else {
            return "Limit Counter"
        }
        return first.snapshot.accountDisplayName
    }
    func compactLockScreenLabel(for metric: LockScreenMetric) -> String {
        var label = metric.window.label
        if metric.snapshot.providerID == .openai {
            label = label.replacingOccurrences(of: "GPT-5.3-Codex-Spark", with: "5.3 Spark")
            label = label.replacingOccurrences(of: "Codex Spark", with: "Spark")
            label = label.replacingOccurrences(of: " Weekly", with: " Wk")
        }
        if let badge = metric.snapshot.accountBadgeText {
            return "\(badge) · \(label)"
        }
        return label
    }
}
#endif
