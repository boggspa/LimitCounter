import WidgetKit
import SwiftUI
import AppIntents

// MARK: - Double Provider Entry View

public struct DoubleProviderWidgetEntryView: View {
    @Environment(\.widgetFamily) private var family
    let entry: QuotaWidgetEntry

    public init(entry: QuotaWidgetEntry) {
        self.entry = entry
    }

    public var body: some View {
        HStack(spacing: 0) {
            if entry.snapshots.count > 0 {
                QuotaCardSmallView(snapshot: entry.snapshots[0], style: .bare)
                    .padding(10)
                    .frame(maxWidth: .infinity)
            }

            if entry.snapshots.count > 1 {
                Divider().overlay(Color.white.opacity(0.12))
                    .padding(.vertical, 12)

                QuotaCardSmallView(snapshot: entry.snapshots[1], style: .bare)
                    .padding(10)
                    .frame(maxWidth: .infinity)
            } else if entry.snapshots.count == 1 {
                Color.clear
                    .frame(maxWidth: .infinity)
            }
        }
        .containerBackground(for: .widget) {
            WidgetLiquidGlassBackground()
        }
        .preferredColorScheme(.dark)
    }
}

