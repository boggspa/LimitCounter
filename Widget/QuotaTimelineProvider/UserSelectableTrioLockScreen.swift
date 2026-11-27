import WidgetKit
import SwiftUI
import AppIntents

// MARK: - User-Selectable Trio (Lock Screen)

#if os(iOS)

/// Configuration intent for the user-selectable 3-meter Lock Screen widget.
/// Same shape as `SelectQuotaIntent` (a free-form metrics array) so the
/// existing `QuotaWindowEntity` picker UI is reused as-is — but kept as a
/// separate intent type so the widget gallery shows it as its own entry
/// (distinct title/description from the 2-meter version).
public struct SelectQuotaTrioIntent: WidgetConfigurationIntent {
    public static var title: LocalizedStringResource = "Custom Trio"
    public static var description = IntentDescription("Pick three meters to monitor on your Lock Screen.")

    @Parameter(title: "Selected Metrics")
    public var metrics: [QuotaWindowEntity]?

    public init() {}

    public static var parameterSummary: some ParameterSummary {
        Summary("Show \(\.$metrics)")
    }
}

#endif

/// One row in the trio. Carries everything the row view needs to render
/// without poking back at the original snapshot — including the raw
/// `resetDate` so the row view can show an inline countdown like
/// "5d 7h 18m" alongside the percentage (matching the 2-meter widget's
/// visual style).
public struct SelectQuotaTrioMeterRow: Identifiable, Hashable {
    public let id: String
    public let providerID: ProviderID
    /// Window label, prefixed with the account badge for secondary accounts.
    /// The provider icon identifies the provider; the badge distinguishes two
    /// accounts' "Weekly" meters without repeating the provider name.
    public let title: String
    public let valueText: String
    public let fraction: Double
    public let accentHex: String
    public let resetDate: Date?
    public let hasExplicitLimit: Bool
    public let pace: QuotaPace?
    public let segmentCount: Int?
}

#if os(iOS)

/// Entry payload for the trio widget — a pre-built array of stack rows.
public struct SelectQuotaTrioEntry: TimelineEntry {
    public let date: Date
    public let rows: [SelectQuotaTrioMeterRow]

    public static var placeholder: SelectQuotaTrioEntry {
        SelectQuotaTrioEntry(
            date: .now,
            rows: SelectQuotaTrioRowBuilder.rows(
                from: MockData.allSnapshots,
                selectedMetricIDs: nil,
                at: .now
            )
        )
    }
}

@available(iOS 16.0, macOS 13.0, *)
public struct SelectQuotaTrioTimelineProvider: AppIntentTimelineProvider {
    private let store = QuotaSnapshotStore.shared

    public init() {}

    public func placeholder(in context: Context) -> SelectQuotaTrioEntry {
        .placeholder
    }

    public func snapshot(for configuration: SelectQuotaTrioIntent, in context: Context) async -> SelectQuotaTrioEntry {
        let snapshots = context.isPreview ? MockData.allSnapshots : store.loadSnapshots()
        return SelectQuotaTrioEntry(
            date: .now,
            rows: SelectQuotaTrioRowBuilder.rows(
                from: snapshots,
                selectedMetricIDs: configuration.metrics?.map(\.id),
                at: .now
            )
        )
    }

    public func timeline(for configuration: SelectQuotaTrioIntent, in context: Context) async -> Timeline<SelectQuotaTrioEntry> {
        let now = Date()
        let snapshots = store.loadSnapshots()
        let entry = SelectQuotaTrioEntry(
            date: now,
            rows: SelectQuotaTrioRowBuilder.rows(
                from: snapshots,
                selectedMetricIDs: configuration.metrics?.map(\.id),
                at: now
            )
        )
        return Timeline(entries: [entry], policy: .after(now.addingTimeInterval(UsageRefreshCadence.requestedRefreshInterval)))
    }
}

#endif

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

#if os(iOS)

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

/// Per-row view for the trio widget. Sized to match the 2-meter widget's
/// look: 10pt label/value, 3pt progress bar, small provider icon for
/// disambiguation since rows can come from different providers. The row
/// stretches vertically to fill whatever frame its parent gives it, with
/// the content top-aligned so bars sit consistently across rows.
private struct SelectQuotaTrioMeterRowView: View {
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

