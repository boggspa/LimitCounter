import WidgetKit
import SwiftUI
import AppIntents

// MARK: - Wide Widget Entry View (2x4 grid for up to 8 providers)

public struct WideWidgetEntryView: View {
    let entry: QuotaWidgetEntry

    public init(entry: QuotaWidgetEntry) {
        self.entry = entry
    }

    public var body: some View {
        VStack(spacing: 0) {
            HStack(spacing: 0) {
                ForEach(0..<4) { index in
                    if entry.snapshots.count > index {
                        QuotaCardSmallView(snapshot: entry.snapshots[index], style: .bare)
                            .padding(8)
                            .frame(maxWidth: .infinity, maxHeight: .infinity)

                        if index < 3 {
                            Divider().overlay(Color.white.opacity(0.12))
                                .padding(.vertical, 8)
                        }
                    } else {
                        Color.clear
                            .frame(maxWidth: .infinity, maxHeight: .infinity)
                        if index < 3 {
                            Spacer().frame(width: 1)
                        }
                    }
                }
            }

            if entry.snapshots.count > 4 {
                Divider().overlay(Color.white.opacity(0.12))
                    .padding(.horizontal, 8)

                HStack(spacing: 0) {
                    ForEach(4..<8) { index in
                        if entry.snapshots.count > index {
                            QuotaCardSmallView(snapshot: entry.snapshots[index], style: .bare)
                                .padding(8)
                                .frame(maxWidth: .infinity, maxHeight: .infinity)

                            if index < 7 {
                                Divider().overlay(Color.white.opacity(0.12))
                                    .padding(.vertical, 8)
                            }
                        } else {
                            Color.clear
                                .frame(maxWidth: .infinity, maxHeight: .infinity)
                            if index < 7 {
                                Spacer().frame(width: 1)
                            }
                        }
                    }
                }
            }
        }
        .padding(8)
        .containerBackground(for: .widget) {
            WidgetLiquidGlassBackground()
        }
        .preferredColorScheme(.dark)
    }
}

