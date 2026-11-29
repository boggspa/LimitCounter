import WidgetKit
import SwiftUI
import AppIntents

// MARK: - Widget Entry View (dispatcher)

extension QuotaWidgetEntryView {
    #if os(iOS)

    var accessoryCircularView: some View {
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
    var accessoryRectangularView: some View {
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
    var accessoryInlineView: some View {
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
    var smallView: some View {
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
    var mediumView: some View {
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
}
