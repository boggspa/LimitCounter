import WidgetKit
import SwiftUI
import AppIntents

// MARK: - Widget Entry View (dispatcher)

public struct QuotaWidgetEntryView: View {
    @Environment(\.widgetFamily) private var family
    let entry: QuotaWidgetEntry

    public init(entry: QuotaWidgetEntry) {
        self.entry = entry
    }

    public var body: some View {
        Group {
            switch family {
            case .systemSmall:
                smallView
            case .systemMedium:
                mediumView
            case .systemLarge:
                largeView
            #if os(iOS)
            case .accessoryCircular:
                accessoryCircularView
            case .accessoryRectangular:
                accessoryRectangularView
            case .accessoryInline:
                accessoryInlineView
            #endif
            default:
                smallView
            }
        }
        .preferredColorScheme(.dark)
    }

    #if os(iOS)
    private var accessoryCircularView: some View {
        Group {
            if let first = entry.snapshots.first,
               let window = first.summaryWindows.first {
                Gauge(value: window.fractionUsed) {
                    ProviderBrandIconView(providerID: first.providerID, size: 12)
                } currentValueLabel: {
                    Text(window.leadingValueText)
                        .font(.system(size: 10, weight: .bold))
                }
                .gaugeStyle(.accessoryCircular)
            } else {
                Image(systemName: "chart.bar.fill")
            }
        }
        .containerBackground(for: .widget) {
            Color.clear
        }
    }

    private var accessoryRectangularView: some View {
        let metrics = Array(lockScreenMetrics.prefix(2))

        return VStack(alignment: .leading, spacing: 2) {
            if let firstMetric = metrics.first {
                HStack(spacing: 4) {
                    ProviderBrandIconView(providerID: firstMetric.snapshot.providerID, size: 11)
                    Text(lockScreenTitle(for: metrics))
                        .font(.system(size: 11, weight: .bold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.75)
                }

                ForEach(metrics) { metric in
                    lockScreenMeterRow(metric)
                }
            }
        }
        .containerBackground(for: .widget) {
            Color.clear
        }
    }

    private struct LockScreenMetric: Identifiable {
        let id: String
        let snapshot: QuotaSnapshot
        let window: QuotaWindow
    }

    private var lockScreenMetrics: [LockScreenMetric] {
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

    private func lockScreenMeterRow(_ metric: LockScreenMetric) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            HStack(alignment: .firstTextBaseline, spacing: 4) {
                Text(compactLockScreenLabel(for: metric))
                    .font(.system(size: 10, weight: .semibold))
                    .lineLimit(1)
                    .minimumScaleFactor(0.65)

                Spacer(minLength: 4)

                if let resetText = compactResetText(for: metric.window) {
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

    private func lockScreenTitle(for metrics: [LockScreenMetric]) -> String {
        let accounts = Set(metrics.map(\.snapshot.accountKey))
        guard accounts.count == 1, let first = metrics.first else {
            return "Limit Counter"
        }
        return first.snapshot.accountDisplayName
    }

    private func compactLockScreenLabel(for metric: LockScreenMetric) -> String {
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

    private func compactResetText(for window: QuotaWindow) -> String? {
        guard let resetDate = window.resetDate else { return nil }
        let text = resetDate.countdownString
        return text.hasPrefix("in ") ? String(text.dropFirst(3)) : text
    }

    private var accessoryInlineView: some View {
        Group {
            if let first = entry.snapshots.first,
               let window = first.summaryWindows.first {
                Text("\(first.accountDisplayName): \(window.leadingValueText)")
            } else {
                Text("Limit Counter")
            }
        }
        .containerBackground(for: .widget) {
            Color.clear
        }
    }
    #endif

    private var smallView: some View {
        Group {
            if let first = entry.snapshots.first {
                QuotaCardSmallView(snapshot: first, style: .bare)
                    .padding(10)
            } else {
                emptyState
            }
        }
        .containerBackground(for: .widget) {
            WidgetLiquidGlassBackground()
        }
    }

    private var mediumView: some View {
        GeometryReader { geo in
            HStack(spacing: 0) {
                if let first = entry.snapshots.first {
                    QuotaCardSmallView(snapshot: first, style: .bare)
                        .padding(10)
                        .frame(maxWidth: .infinity)
                }

                if entry.snapshots.count > 1 {
                    Divider().overlay(Color.white.opacity(0.12))
                        .padding(.vertical, 8)

                    QuotaCardSmallView(snapshot: entry.snapshots[1], style: .bare)
                        .padding(10)
                        .frame(maxWidth: .infinity)
                }
            }
        }
        .containerBackground(for: .widget) {
            WidgetLiquidGlassBackground()
        }
    }

    private var largeView: some View {
        GeometryReader { geo in
            VStack(spacing: 0) {
                HStack(spacing: 0) {
                    if entry.snapshots.count > 0 {
                        QuotaCardSmallView(snapshot: entry.snapshots[0], style: .bare)
                            .padding(10)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                    if entry.snapshots.count > 1 {
                        Divider().overlay(Color.white.opacity(0.12))
                            .padding(.vertical, 12)
                        QuotaCardSmallView(snapshot: entry.snapshots[1], style: .bare)
                            .padding(10)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                    }
                }

                if entry.snapshots.count > 2 {
                    Divider().overlay(Color.white.opacity(0.12))
                        .padding(.horizontal, 12)

                    HStack(spacing: 0) {
                        QuotaCardSmallView(snapshot: entry.snapshots[2], style: .bare)
                            .padding(10)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)

                        if entry.snapshots.count > 3 {
                            Divider().overlay(Color.white.opacity(0.12))
                                .padding(.vertical, 12)
                            QuotaCardSmallView(snapshot: entry.snapshots[3], style: .bare)
                                .padding(10)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                        }
                    }
                }
            }
        }
        .containerBackground(for: .widget) {
            WidgetLiquidGlassBackground()
        }
    }

    private var emptyState: some View {
        VStack(spacing: 6) {
            Image(systemName: "chart.bar.fill")
                .font(.title2)
                .foregroundStyle(.secondary)
            Text("Open app to configure")
                .font(.caption)
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .containerBackground(for: .widget) {
            WidgetLiquidGlassBackground()
        }
    }
}

