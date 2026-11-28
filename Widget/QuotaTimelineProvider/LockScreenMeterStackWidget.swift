import WidgetKit
import SwiftUI
import AppIntents

// MARK: - Lock Screen Meter Stack Widget
#if os(iOS)

public enum LockScreenMeterMode: String, AppEnum {
    case session5h
    case weekly

    public static var typeDisplayRepresentation: TypeDisplayRepresentation = "Meter Group"
    public static var caseDisplayRepresentations: [LockScreenMeterMode: DisplayRepresentation] = [
        .session5h: "5H",
        .weekly: "Weekly"
    ]

    var title: String {
        switch self {
        case .session5h:
            return "5H"
        case .weekly:
            return "Weekly"
        }
    }

    var shortTag: String {
        switch self {
        case .session5h:
            return "5H"
        case .weekly:
            return "W"
        }
    }
}

public struct LockScreenMetersIntent: WidgetConfigurationIntent {
    public static var title: LocalizedStringResource = "Meter Stack"
    public static var description = IntentDescription("Show a compact 5H or weekly quota stack on the Lock Screen.")

    @Parameter(title: "Meters")
    public var mode: LockScreenMeterMode?

    @Parameter(title: "Fill Weekly with Codex Submeters")
    public var fillWithCodexSubmeters: Bool?

    public init() {
        self.mode = .session5h
        self.fillWithCodexSubmeters = true
    }

    public static var parameterSummary: some ParameterSummary {
        Summary("Show \(\.$mode)")
    }
}

public struct LockScreenMetersEntry: TimelineEntry {
    public let date: Date
    public let mode: LockScreenMeterMode
    public let rows: [LockScreenMeterStackRow]

    public static var placeholder: LockScreenMetersEntry {
        LockScreenMetersEntry(
            date: .now,
            mode: .session5h,
            rows: LockScreenMeterStackSelector.rows(from: MockData.allSnapshots, mode: .session5h, at: .now)
        )
    }
}

public struct LockScreenMetersTimelineProvider: AppIntentTimelineProvider {
    private let store = QuotaSnapshotStore.shared

    public func placeholder(in context: Context) -> LockScreenMetersEntry {
        .placeholder
    }

    public func snapshot(for configuration: LockScreenMetersIntent, in context: Context) async -> LockScreenMetersEntry {
        let snapshots = context.isPreview ? MockData.allSnapshots : store.loadSnapshots()
        return entry(
            from: snapshots,
            mode: configuration.mode ?? .session5h,
            fillWithCodexSubmeters: configuration.fillWithCodexSubmeters ?? true,
            at: .now
        )
    }

    public func timeline(for configuration: LockScreenMetersIntent, in context: Context) async -> Timeline<LockScreenMetersEntry> {
        let now = Date()
        let snapshots = store.loadSnapshots()
        let entry = entry(
            from: snapshots,
            mode: configuration.mode ?? .session5h,
            fillWithCodexSubmeters: configuration.fillWithCodexSubmeters ?? true,
            at: now
        )
        return Timeline(entries: [entry], policy: .after(now.addingTimeInterval(UsageRefreshCadence.requestedRefreshInterval)))
    }

    private func entry(
        from snapshots: [QuotaSnapshot],
        mode: LockScreenMeterMode,
        fillWithCodexSubmeters: Bool,
        at date: Date
    ) -> LockScreenMetersEntry {
        LockScreenMetersEntry(
            date: date,
            mode: mode,
            rows: LockScreenMeterStackSelector.rows(
                from: snapshots,
                mode: mode,
                fillWithCodexSubmeters: fillWithCodexSubmeters,
                at: date
            )
        )
    }
}

public struct LockScreenMetersEntryView: View {
    let entry: LockScreenMetersEntry

    public init(entry: LockScreenMetersEntry) {
        self.entry = entry
    }

    public var body: some View {
        GeometryReader { proxy in
            let maxRows = proxy.size.height >= 74 ? 6 : 5
            let rows = Array(entry.rows.prefix(maxRows))

            VStack(alignment: .leading, spacing: 0) {
                ForEach(Array(rows.enumerated()), id: \.element.id) { index, row in
                    LockScreenMeterStackRowView(
                        row: row,
                        modeTag: index == 0 ? entry.mode.shortTag : nil
                    )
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

public struct AIUsageLockScreenMetersWidget: Widget {
    public static let kind = "AIUsageLockScreenMetersWidget"

    public init() {}

    public var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: Self.kind, intent: LockScreenMetersIntent.self, provider: LockScreenMetersTimelineProvider()) { entry in
            LockScreenMetersEntryView(entry: entry)
        }
        .configurationDisplayName("Limit Counter - Meter Stack")
        .description("Lock Screen stack for 5H or weekly AI quota meters.")
        .supportedFamilies([.accessoryRectangular])
        .contentMarginsDisabled()
    }
}



#endif

