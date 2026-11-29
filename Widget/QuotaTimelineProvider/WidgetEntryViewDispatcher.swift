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
    #endif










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

    var emptyState: some View {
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

