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


#if os(iOS)




#endif

