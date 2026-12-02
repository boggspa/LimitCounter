import WidgetKit
import SwiftUI
import AppIntents

// MARK: - Activity Heatmap Widget

public struct ActivityHeatmapWidgetEntryView: View {
    @Environment(\.widgetFamily) private var family
    let entry: QuotaWidgetEntry

    private let events: [UsageEvent]
    private let hosts: [UUID: ProviderID]

    public init(entry: QuotaWidgetEntry) {
        self.entry = entry
        (events, hosts) = (entry.heatmapHistory ?? ActivityHeatmapHistory()).activity(snapshots: entry.snapshots, now: entry.date)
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
                events: events, hosts: hosts,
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
                events: events, hosts: hosts,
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

    private var todayEvents: [UsageEvent] {
        let startOfToday = Calendar.current.startOfDay(for: Date())
        return events.filter { $0.timestamp >= startOfToday }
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



public struct AIUsageHeatmapWidget: Widget {
    public static let kind = "AIUsageHeatmapWidget"

    public init() {}

    public var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: QuotaTimelineProvider(includesActivityHistory: true)) { entry in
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

