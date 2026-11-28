import WidgetKit
import SwiftUI
import AppIntents


#if os(iOS)
// MARK: - SelectQuotaTrioEntryView

public struct SelectQuotaTrioEntryView: View {
    let entry: SelectQuotaTrioEntry

    public init(entry: SelectQuotaTrioEntry) {
        self.entry = entry
    }

    public var body: some View {
        GeometryReader { proxy in
            // accessoryRectangular is ~74pt tall on most devices; split
            // evenly across 3 rows. Use a small inter-row gap so bars
            // don't visually merge into adjacent text. Clamp to a sane
            // minimum so we degrade gracefully on smaller chrome.
            let interRowGap: CGFloat = 2
            let rowHeight = max(
                (proxy.size.height - interRowGap * CGFloat(SelectQuotaTrioRowBuilder.maxRows - 1)) / CGFloat(SelectQuotaTrioRowBuilder.maxRows),
                18
            )

            VStack(alignment: .leading, spacing: interRowGap) {
                ForEach(entry.rows.prefix(SelectQuotaTrioRowBuilder.maxRows)) { row in
                    SelectQuotaTrioMeterRowView(row: row)
                        .frame(height: rowHeight)
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        }
        .containerBackground(for: .widget) {
            Color.clear
        }
        .preferredColorScheme(.dark)
    }
}


// MARK: - SelectQuotaTrioMeterRowView

/// Per-row view for the trio widget. Sized to match the 2-meter widget's
/// look: 10pt label/value, 3pt progress bar, small provider icon for
/// disambiguation since rows can come from different providers. The row
/// stretches vertically to fill whatever frame its parent gives it, with
/// the content top-aligned so bars sit consistently across rows.
struct SelectQuotaTrioMeterRowView: View {
    let row: SelectQuotaTrioMeterRow

    private var accent: Color {
        Color(hex: row.accentHex)
    }

    /// Compact countdown string: "5d 7h 18m", "3h 11m", "now". Returns
    /// nil when there's no reset date so the row collapses cleanly.
    private var resetText: String? {
        guard let resetDate = row.resetDate else { return nil }
        let text = resetDate.countdownString
        return text.hasPrefix("in ") ? String(text.dropFirst(3)) : text
    }

    var body: some View {
        HStack(spacing: 4) {
            ProviderBrandIconView(providerID: row.providerID, size: 11)
                .frame(width: 12, height: 12)

            VStack(alignment: .leading, spacing: 1.5) {
                HStack(alignment: .firstTextBaseline, spacing: 3) {
                    Text(row.title)
                        .font(.system(size: 10, weight: .semibold))
                        .lineLimit(1)
                        .minimumScaleFactor(0.6)

                    Spacer(minLength: 3)

                    if let resetText {
                        Text(resetText)
                            .font(.system(size: 8.5, weight: .medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .minimumScaleFactor(0.7)
                    }

                    Text(row.valueText)
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(usageColor(for: row.fraction, accentColor: accent))
                        .lineLimit(1)
                        .minimumScaleFactor(0.65)
                        .monospacedDigit()
                        .widgetAccentable(true)
                }

                if row.hasExplicitLimit {
                    QuotaProgressBar(
                        fraction: row.fraction,
                        accentColor: accent,
                        height: 3,
                        pace: row.pace,
                        segmentCount: row.segmentCount
                    )
                    .widgetAccentable(true)
                }
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
    }
}


// MARK: - AIUsageLockScreenTrioWidget

public struct AIUsageLockScreenTrioWidget: Widget {
    public static let kind = "AIUsageLockScreenTrioWidget"

    public init() {}

    public var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: Self.kind, intent: SelectQuotaTrioIntent.self, provider: SelectQuotaTrioTimelineProvider()) { entry in
            SelectQuotaTrioEntryView(entry: entry)
        }
        .configurationDisplayName("Limit Counter - Custom Trio")
        .description("Lock Screen stack of three user-selected meters.")
        .supportedFamilies([.accessoryRectangular])
        .contentMarginsDisabled()
    }
}

#endif
