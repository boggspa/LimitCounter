import WidgetKit
import SwiftUI
import AppIntents

// MARK: - Activity Heatmap Widget

public struct ActivityHeatmapWidgetEntryView: View {
    @Environment(\.widgetFamily) private var family
    let entry: QuotaWidgetEntry

    public init(entry: QuotaWidgetEntry) {
        self.entry = entry
    }

    public var body: some View {
        Group {
            switch family {
            case .systemSmall:
                systemHeatmapView(columns: 14, rows: 6, showsSubtitle: false)
            case .systemMedium:
                systemHeatmapView(columns: 21, rows: 8, showsSubtitle: true)
            case .systemLarge:
                systemHeatmapView(columns: 30, rows: 12, showsSubtitle: true)
            #if os(iOS)
            case .accessoryCircular:
                accessoryCircularView
            case .accessoryRectangular:
                accessoryRectangularView
            case .accessoryInline:
                accessoryInlineView
            #endif
            default:
                systemHeatmapView(columns: 14, rows: 6, showsSubtitle: false)
            }
        }
        .preferredColorScheme(.dark)
    }

    private func systemHeatmapView(columns: Int, rows: Int, showsSubtitle: Bool) -> some View {
        VStack(alignment: .leading, spacing: showsSubtitle ? 8 : 6) {
            systemHeader(columns: columns, showsSubtitle: showsSubtitle)

            ActivityHeatmapGrid(
                snapshots: entry.snapshots,
                columns: columns,
                rows: rows
            )
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(showsSubtitle ? 14 : 10)
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
        .containerBackground(for: .widget) {
            WidgetLiquidGlassBackground()
        }
    }

    private func systemHeader(columns: Int, showsSubtitle: Bool) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: ProviderID.heatmap.iconName)
                .font(.system(size: showsSubtitle ? 16 : 13, weight: .bold))
                .foregroundStyle(ProGlassTheme.accent)

            VStack(alignment: .leading, spacing: 1) {
                Text("Activity")
                    .font(showsSubtitle ? .headline.weight(.bold) : .caption.weight(.bold))
                    .foregroundStyle(.white)
                    .lineLimit(1)

                if showsSubtitle {
                    Text("Last \(columns) days")
                        .font(.caption2)
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }

            Spacer(minLength: 6)

            Text(todaySummary)
                .font(.caption2.weight(.semibold))
                .foregroundStyle(ProGlassTheme.accent)
                .lineLimit(1)
                .minimumScaleFactor(0.7)
        }
    }

    #if os(iOS)
    private var accessoryCircularView: some View {
        Gauge(value: todayGaugeValue) {
            Image(systemName: ProviderID.heatmap.iconName)
        } currentValueLabel: {
            Text(shortTodayValue)
                .font(.system(size: 10, weight: .bold))
                .minimumScaleFactor(0.7)
        }
        .gaugeStyle(.accessoryCircular)
        .containerBackground(for: .widget) {
            Color.clear
        }
    }

    private var accessoryRectangularView: some View {
        VStack(alignment: .leading, spacing: 2) {
            HStack(spacing: 4) {
                Image(systemName: ProviderID.heatmap.iconName)
                    .font(.system(size: 10, weight: .bold))

                Text("Activity")
                    .font(.system(size: 11, weight: .bold))
                    .lineLimit(1)

                Spacer(minLength: 4)

                Text(shortTodayValue)
                    .font(.system(size: 10, weight: .bold))
                    .monospacedDigit()
                    .lineLimit(1)
                    .minimumScaleFactor(0.7)
            }

            ActivityHeatmapGrid(
                snapshots: entry.snapshots,
                columns: 12,
                rows: 4,
                cellSpacing: 1
            )
            .frame(height: 22)
        }
        .containerBackground(for: .widget) {
            Color.clear
        }
    }

    private var accessoryInlineView: some View {
        Text("Activity \(todaySummary)")
    }
    #endif

    private var dedupedEvents: [UsageEvent] {
        var seen = Set<UUID>()
        return entry.snapshots
            .flatMap(\.events)
            .filter { seen.insert($0.id).inserted }
    }

    private var todayEvents: [UsageEvent] {
        let startOfToday = Calendar.current.startOfDay(for: Date())
        return dedupedEvents.filter { $0.timestamp >= startOfToday }
    }

    private var todayTokens: Double {
        todayEvents.compactMap(\.tokens).reduce(0, +)
    }

    private var todaySummary: String {
        if todayTokens > 0 {
            return "\(todayTokens.compactString) today"
        }

        if !todayEvents.isEmpty {
            return "\(todayEvents.count) today"
        }

        return "No activity"
    }

    private var shortTodayValue: String {
        if todayTokens > 0 {
            return todayTokens.compactString
        }

        return "\(todayEvents.count)"
    }

    private var todayGaugeValue: Double {
        if todayTokens > 0 {
            return min(todayTokens / 10_000, 1)
        }

        return min(Double(todayEvents.count) / 24, 1)
    }
}

private struct ActivityHeatmapGrid: View {
    let columns: Int
    let rows: Int
    let cellSpacing: CGFloat

    private let referenceDayStart: Date
    private let bucketMap: [ActivityHeatmapBucketKey: [UsageEvent]]
    private let providerByEventID: [UUID: ProviderID]

    init(
        snapshots: [QuotaSnapshot],
        columns: Int,
        rows: Int,
        cellSpacing: CGFloat = 2
    ) {
        self.columns = columns
        self.rows = rows
        self.cellSpacing = cellSpacing

        let calendar = Calendar.current
        let referenceDayStart = calendar.startOfDay(for: Date())
        self.referenceDayStart = referenceDayStart

        let cutoff = calendar.date(byAdding: .day, value: -(columns - 1), to: referenceDayStart) ?? referenceDayStart
        var seen = Set<UUID>()
        var events: [UsageEvent] = []
        var providerByEventID: [UUID: ProviderID] = [:]

        for snapshot in snapshots {
            let providerID = snapshot.providerID == .codexTelemetry ? ProviderID.openai : snapshot.providerID

            for event in snapshot.events where event.timestamp >= cutoff {
                providerByEventID[event.id] = providerID
                if seen.insert(event.id).inserted {
                    events.append(event)
                }
            }
        }

        self.providerByEventID = providerByEventID
        self.bucketMap = Dictionary(grouping: events) { event in
            Self.bucketKey(for: event.timestamp, rows: rows, calendar: calendar)
        }
    }

    var body: some View {
        GeometryReader { proxy in
            let cellWidth = max(2, (proxy.size.width - CGFloat(columns - 1) * cellSpacing) / CGFloat(columns))
            let cellHeight = max(2, (proxy.size.height - CGFloat(rows - 1) * cellSpacing) / CGFloat(rows))
            let cellSize = min(cellWidth, cellHeight)

            HStack(alignment: .top, spacing: cellSpacing) {
                ForEach(0..<columns, id: \.self) { column in
                    VStack(spacing: cellSpacing) {
                        ForEach(0..<rows, id: \.self) { row in
                            heatmapCell(events: eventsFor(column: column, row: row))
                                .frame(width: cellSize, height: cellSize)
                        }
                    }
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .center)
        }
    }

    private func dateFor(column: Int) -> Date {
        Calendar.current.date(
            byAdding: .day,
            value: -(columns - 1 - column),
            to: referenceDayStart
        ) ?? referenceDayStart
    }

    private func eventsFor(column: Int, row: Int) -> [UsageEvent] {
        let dayStart = Calendar.current.startOfDay(for: dateFor(column: column))
        return bucketMap[ActivityHeatmapBucketKey(dayStart: dayStart, row: row)] ?? []
    }

    private func heatmapCell(events: [UsageEvent]) -> some View {
        RoundedRectangle(cornerRadius: 1.8, style: .continuous)
            .fill(colorForEvents(events).opacity(intensityForEvents(events)))
            .overlay(
                RoundedRectangle(cornerRadius: 1.8, style: .continuous)
                    .stroke(Color.white.opacity(events.isEmpty ? 0.025 : 0.10), lineWidth: 0.4)
            )
    }

    private func intensityForEvents(_ events: [UsageEvent]) -> Double {
        guard !events.isEmpty else { return 0.08 }

        let tokenTotal = events.compactMap(\.tokens).reduce(0, +)
        if tokenTotal > 0 {
            if tokenTotal < 100 { return 0.35 }
            if tokenTotal < 500 { return 0.50 }
            if tokenTotal < 2_000 { return 0.72 }
            return 1.0
        }

        if events.count < 2 { return 0.28 }
        if events.count < 4 { return 0.46 }
        if events.count < 8 { return 0.66 }
        return 0.90
    }

    private func colorForEvents(_ events: [UsageEvent]) -> Color {
        guard !events.isEmpty else { return Color.white.opacity(0.28) }

        var providerWeights: [ProviderID: Double] = [:]

        for event in events {
            let provider = providerByEventID[event.id] ?? guessProviderFromModel(event.model)
            let weight = event.tokens ?? 100

            if let provider {
                providerWeights[provider, default: 0] += weight
            }
        }

        guard !providerWeights.isEmpty else { return ProGlassTheme.accent }

        let sorted = providerWeights.sorted { $0.value > $1.value }
        let primary = Color(hex: sorted[0].key.accentColorHex)
        return primary
    }

    private func guessProviderFromModel(_ model: String?) -> ProviderID? {
        guard let model = model?.lowercased() else { return nil }
        if model.contains("claude") { return .claude }
        if model.contains("gemini") { return .gemini }
        if model.contains("codex") { return .openai }
        if model.contains("gpt") { return .chatgpt }
        if model.contains("kimi") { return .kimi }
        if model.contains("cursor") { return .cursor }
        if model.contains("devin") { return .devin }
        if model.contains("muse") || model.hasPrefix("meta") { return .meta }
        return nil
    }

    private static func bucketKey(for date: Date, rows: Int, calendar: Calendar) -> ActivityHeatmapBucketKey {
        let dayStart = calendar.startOfDay(for: date)
        let hour = calendar.component(.hour, from: date)
        let row = max(0, min(rows - 1, hour * rows / 24))
        return ActivityHeatmapBucketKey(dayStart: dayStart, row: row)
    }
}

private struct ActivityHeatmapBucketKey: Hashable {
    let dayStart: Date
    let row: Int
}

public struct AIUsageHeatmapWidget: Widget {
    public static let kind = "AIUsageHeatmapWidget"

    public init() {}

    public var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: QuotaTimelineProvider()) { entry in
            ActivityHeatmapWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("Limit Counter - Activity")
        .description("Activity heatmap for recent local and synced usage.")
        .supportedFamilies({
            #if os(iOS)
            return [.systemSmall, .systemMedium, .systemLarge, .accessoryCircular, .accessoryRectangular, .accessoryInline]
            #else
            return [.systemSmall, .systemMedium, .systemLarge]
            #endif
        }())
        .contentMarginsDisabled()
    }
}

