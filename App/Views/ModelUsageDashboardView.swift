import SwiftUI
import Charts

/// Model-usage colours: TaskWraith's model-catalogue brand accents, neutral where it has none.
enum UsageColor {
    static let neutral = Color.white.opacity(0.55)

    static func provider(_ identity: String?) -> Color {
        guard let identity, let hex = TaskWraithBranding.hex(for: identity) else { return neutral }
        return Color(hex: hex)
    }
}

struct ModelUsageDashboardView: View {
    @EnvironmentObject var appState: AppStateStore
    @State var selectedSource = ""
    @State var selectedModel = ""
    @State var window: ModelUsageWindow = .month
    @State var showRates = false
    @State var rateSearch = ""

    var body: some View {
        TimelineView(.periodic(from: .now, by: 60)) { timeline in
            let data = ModelUsageInsightData(archive: appState.modelUsage, snapshots: appState.snapshots)
            let aggregate = selectedSource.isEmpty
            let source: ModelUsageInsightSource? = aggregate ? nil : data.sources.first { $0.id == selectedSource }
            let aggregateHasLocal = data.sources.contains { $0.local }
            let sourceID = source?.id ?? ""
            let accent = aggregate ? UsageColor.neutral : (source.flatMap { UsageColor.provider(data.brand(of: $0, window: window, now: timeline.date)) } ?? UsageColor.neutral)
            let entries = data.selected(source: sourceID, model: selectedModel, window: window, now: timeline.date)
            let totals = ModelUsageInsightTotals(entries)
            let chartRows = data.chartRows(source: sourceID, model: selectedModel)
            ScrollView {
                LazyVStack(alignment: .leading, spacing: 8) {
                    header
                    if data.sources.isEmpty {
                        emptyState
                    } else {
                        controls(data: data, source: sourceID)
                        if aggregate || source == nil {
                            aggregateBody(data: data, totals: totals, chartRows: chartRows, now: timeline.date, hasLocal: aggregateHasLocal, accent: accent)
                        } else if let source {
                            perSourceBody(data: data, source: source, totals: totals, entries: entries, chartRows: chartRows, now: timeline.date, accent: accent)
                        }
                    }
                    StackCard(accent: .white) { rates }
                    Text("API equivalent is a hypothetical standard-rate cost, not billed. Each record is priced alone (\(ModelRateCatalog.version) rates); unknown splits or tiers show as ranges and unknown models stay unpriced.")
                        .font(.system(size: 9)).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
                        .help("A long-context tier applies only when one call's prompt reached it. Historical discounts, fast mode, tools and taxes may differ. Cache writes use the input rate; reasoning is included in output. No fallback rate is used.")
                }
                .padding(10)
                .frame(maxWidth: 1120)
                .frame(maxWidth: .infinity)
            }
            .background(LiquidGlassBackdrop())
            .tint(accent)
        }
        .navigationTitle("Model usage")
        .toolbar {
            ToolbarItem(placement: .primaryAction) {
                Button { appState.refreshModelUsage() } label: {
                    Label("Refresh history", systemImage: "arrow.clockwise")
                }.disabled(appState.isIndexingModelUsage)
            }
        }
        .onChange(of: selectedSource) { _ in selectedModel = "" }
    }

}

let stackCaption = Font.system(size: 9, weight: .semibold, design: .rounded)





/// The meters' 4 pt bar.
struct StackBar: View {
    let fraction: Double
    let color: Color
    var body: some View {
        GeometryReader { geometry in
            ZStack(alignment: .leading) {
                Capsule().fill(Color.white.opacity(0.08))
                Capsule().fill(color.gradient).frame(width: geometry.size.width * min(1, max(0, fraction.isFinite ? fraction : 0)))
            }
        }.frame(height: 4).accessibilityHidden(true)
    }
}

/// A provider's brand mark, or a dot in the source's leading brand when it spans providers.
struct SourceMark: View {
    let provider: ProviderID?
    let accent: Color
    var body: some View {
        Group {
            if let provider { ProviderBrandIconView(providerID: provider, size: 13) }
            else { Circle().fill(accent).frame(width: 7, height: 7) }
        }.frame(width: 16, height: 16)
    }
}

struct ModelUsageTokenChart: View {
    let rows: [ModelUsageRollup]
    let window: ModelUsageWindow
    let now: Date
    let aggregate: Bool
    @State private var selectedDate: Date?

    private var samples: [ModelUsageDay] {
        if window == .hour || window == .day {
            let interval: Double = window == .hour ? 300 : 3600
            let last = floor(now.timeIntervalSince1970 / interval) * interval
            let count = window == .hour ? 12 : 24
            var grouped: [Double: ModelUsageDay] = [:]
            for row in rows where row.seconds <= Int(interval) && row.start <= now {
                let key = floor(row.start.timeIntervalSince1970 / interval) * interval
                var point = grouped[key] ?? ModelUsageDay(date: Date(timeIntervalSince1970: key))
                point.tokens += row.tokens.total; point.requests += row.requests; point.runs += row.runs; grouped[key] = point
            }
            return (0..<count).reversed().map { offset in
                let key = last - Double(offset) * interval
                return grouped[key] ?? ModelUsageDay(date: Date(timeIntervalSince1970: key))
            }
        }
        return ModelUsageCalendar.days(rows, count: window == .week ? 7 : window == .month ? 30 : 90, now: now)
    }

    var body: some View {
        let points = samples
        let vendors = Dictionary(grouping: rows, by: { row -> Date in
            if window == .hour || window == .day {
                let interval: Double = window == .hour ? 300 : 3600
                return Date(timeIntervalSince1970: floor(row.start.timeIntervalSince1970 / interval) * interval)
            }
            return Calendar.current.startOfDay(for: row.start)
        }).compactMapValues { ModelUsageDisplayIdentity.dominant(in: $0) }
        let selected = selectedDate.flatMap { date in points.min { abs($0.date.timeIntervalSince(date)) < abs($1.date.timeIntervalSince(date)) } }
        StackSection(title: "Volume", caption: "\(window.rawValue) · drag to inspect\(aggregate ? " · sources may overlap" : "")") {
            Chart(points) { point in
                BarMark(x: .value("Date", point.date), y: .value("Tokens", point.tokens))
                    .foregroundStyle(UsageColor.provider(vendors[point.date]).gradient)
                    .cornerRadius(2)
                if let selected, selected.id == point.id {
                    RuleMark(x: .value("Selected", point.date)).foregroundStyle(.white.opacity(0.5))
                }
            }
            .chartXSelection(value: $selectedDate)
            .chartXAxis { AxisMarks { _ in AxisGridLine(); AxisValueLabel().font(.system(size: 8)) } }
            .chartYAxis { AxisMarks(position: .leading) { value in AxisGridLine(); AxisValueLabel { if let number = value.as(Double.self) { Text(ModelUsageFormat.tokens(number)).font(.system(size: 8)) } } } }
            .frame(height: 96)
            HStack {
                if let selected {
                    Text(selected.date.formatted(date: .abbreviated, time: window == .hour || window == .day ? .shortened : .omitted))
                    Spacer()
                    Text("\(ModelUsageFormat.tokens(selected.tokens)) tokens · \(ModelUsageFormat.requests(Double(selected.requests), runs: Double(selected.runs)))").monospacedDigit()
                } else {
                    Text("Peak \(ModelUsageFormat.tokens(points.map(\.tokens).max() ?? 0))")
                    Spacer()
                    Text("\(points.filter { $0.tokens > 0 }.count) active intervals")
                }
            }.font(.system(size: 9)).foregroundStyle(.secondary)
        }
    }
}

let heatCell: CGFloat = 11

struct ModelUsageActivityGrid: View {
    let rows: [ModelUsageRollup]
    let now: Date
    @State private var selected: String?
    private let calendar = Calendar.current

    var body: some View {
        let days = ModelUsageCalendar.days(rows, count: 90, now: now)
        let grouped = Dictionary(grouping: rows.filter { $0.start <= now && $0.start >= days[0].date }, by: { "\(calendar.startOfDay(for: $0.start).timeIntervalSince1970)|\(ModelUsageCalendar.twoHourIndex($0.start))" })
        let cells = grouped.mapValues { $0.reduce(0) { $0 + $1.tokens.total } }
        let vendors = grouped.compactMapValues { ModelUsageDisplayIdentity.dominant(in: $0) }
        let maxTokens = max(1, cells.values.max() ?? 1)
        StackSection(title: "Activity", caption: "90 days · 2h cells · \(calendar.timeZone.abbreviation() ?? "local")") {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 4) {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(" ").font(.system(size: 7)).frame(height: 10)
                        ForEach(0..<12) { hour in
                            Text(hour.isMultiple(of: 2) ? String(format: "%02d", hour * 2) : " ").font(.system(size: 7).monospacedDigit())
                                .foregroundStyle(.tertiary).frame(height: heatCell)
                        }
                    }
                    HStack(alignment: .top, spacing: 2) {
                        ForEach(days) { day in
                            VStack(spacing: 2) {
                                Text(calendar.component(.day, from: day.date) == 1 ? day.date.formatted(.dateTime.month(.abbreviated)) : " ")
                                    .font(.system(size: 7)).foregroundStyle(.tertiary).fixedSize().frame(width: heatCell, height: 10, alignment: .leading)
                                ForEach(0..<12) { hour in
                                    let key = "\(day.date.timeIntervalSince1970)|\(hour)"
                                    let value = cells[key] ?? 0
                                    Button { selected = "\(day.date.formatted(date: .abbreviated, time: .omitted)) · \(String(format: "%02d–%02d", hour * 2, hour * 2 + 2))h · \(ModelUsageFormat.tokens(value)) tokens" } label: {
                                        RoundedRectangle(cornerRadius: 2).fill(heatColor(value, maximum: maxTokens, vendor: vendors[key]))
                                            .frame(width: heatCell, height: heatCell)
                                    }.buttonStyle(.plain)
                                    .accessibilityLabel("\(day.date.formatted(date: .complete, time: .omitted)), \(hour * 2) to \(hour * 2 + 2) hours, \(ModelUsageFormat.tokens(value)) tokens")
                                    .help("\(day.date.formatted(date: .abbreviated, time: .omitted)) · \(hour * 2)h · \(ModelUsageFormat.tokens(value)) tokens")
                                }
                            }
                        }
                    }
                }
            }.defaultScrollAnchor(.trailing)
            if let selected { Text(selected).font(.system(size: 9)).foregroundStyle(.secondary) }
            heatLegend(rows)
        }
    }
}

struct ModelUsageYearGrid: View {
    let rows: [ModelUsageRollup]
    let now: Date
    @State private var selected: ModelUsageDay?

    var body: some View {
        let calendar = Calendar.current
        let days = ModelUsageCalendar.days(rows, count: 365, now: now)
        let leading = days.first.map { (calendar.component(.weekday, from: $0.date) + 5) % 7 } ?? 0
        let slots: [ModelUsageDay?] = Array(repeating: nil, count: leading) + days.map { Optional($0) }
        let weeks = (slots.count + 6) / 7
        let maximum = max(1, days.map(\.tokens).max() ?? 1)
        let vendors = Dictionary(grouping: rows, by: { calendar.startOfDay(for: $0.start) })
            .compactMapValues { ModelUsageDisplayIdentity.dominant(in: $0) }
        let streaks = ModelUsageCalendar.streaks(days)
        let active = days.filter { $0.tokens > 0 }
        StackSection(title: "Year", caption: "365 days · Mon–Sun") {
            ScrollView(.horizontal, showsIndicators: false) {
                HStack(alignment: .top, spacing: 4) {
                    VStack(alignment: .trailing, spacing: 2) {
                        Text(" ").font(.system(size: 7)).frame(height: 10)
                        ForEach(["M", "T", "W", "T", "F", "S", "S"].indices, id: \.self) { index in
                            Text(index.isMultiple(of: 2) ? ["M", "T", "W", "T", "F", "S", "S"][index] : " ").font(.system(size: 7))
                                .foregroundStyle(.tertiary).frame(height: heatCell)
                        }
                    }
                    HStack(alignment: .top, spacing: 2) {
                        ForEach(0..<weeks, id: \.self) { week in
                            VStack(spacing: 2) {
                                let monthDay = (0..<7).compactMap { day -> ModelUsageDay? in let index = week * 7 + day; return index < slots.count ? slots[index] : nil }.first { calendar.component(.day, from: $0.date) <= 7 }
                                Text(monthDay?.date.formatted(.dateTime.month(.abbreviated)) ?? " ").font(.system(size: 7)).foregroundStyle(.tertiary)
                                    .fixedSize().frame(width: heatCell, height: 10, alignment: .leading)
                                ForEach(0..<7, id: \.self) { day in
                                    let index = week * 7 + day
                                    if index < slots.count, let value = slots[index] {
                                        Button { selected = value } label: {
                                            RoundedRectangle(cornerRadius: 2).fill(heatColor(value.tokens, maximum: maximum, vendor: vendors[value.date]))
                                                .overlay(RoundedRectangle(cornerRadius: 2).stroke(selected?.date == value.date ? .white : .clear, lineWidth: 1))
                                                .frame(width: heatCell, height: heatCell)
                                        }.buttonStyle(.plain)
                                        .accessibilityLabel("\(value.date.formatted(date: .complete, time: .omitted)), \(ModelUsageFormat.tokens(value.tokens)) tokens, \(ModelUsageFormat.requests(Double(value.requests), runs: Double(value.runs)))")
                                        .help("\(value.date.formatted(date: .abbreviated, time: .omitted)): \(ModelUsageFormat.tokens(value.tokens)) tokens")
                                    } else { Color.clear.frame(width: heatCell, height: heatCell) }
                                }
                            }
                        }
                    }
                }
            }.defaultScrollAnchor(.trailing)
            if let selected {
                Text("\(selected.date.formatted(date: .complete, time: .omitted)) · \(ModelUsageFormat.tokens(selected.tokens)) tokens · \(ModelUsageFormat.requests(Double(selected.requests), runs: Double(selected.runs)))")
                    .font(.system(size: 9)).foregroundStyle(.secondary)
            }
            StackRow(label: "Active days", detail: "streak \(streaks.current)d · longest \(streaks.longest)d", value: "\(active.count)")
            StackRow(label: "Per active day", detail: active.max(by: { $0.tokens < $1.tokens }).map {
                "busiest \($0.date.formatted(date: .abbreviated, time: .omitted)) · \(ModelUsageFormat.tokens($0.tokens))"
            }, value: ModelUsageFormat.tokens(active.reduce(0) { $0 + $1.tokens } / Double(max(1, active.count))))
            heatLegend(rows)
        }
    }
}

func heatColor(_ value: Double, maximum: Double, vendor: String? = nil) -> Color {
    guard value > 0 else { return Color.white.opacity(0.045) }
    let ratio = log1p(value) / log1p(max(1, maximum))
    return UsageColor.provider(vendor).opacity(0.15 + 0.85 * ratio)
}

/// Intensity scale plus the brands whose TaskWraith accents colour the cells.
func heatLegend(_ rows: [ModelUsageRollup]) -> some View {
    let vendors = Array(Set(rows.map { ModelUsageDisplayIdentity.provider(model: $0.model, source: $0.source) })).sorted()
    return HStack(spacing: 8) {
        HStack(spacing: 2) {
            Text("Less")
            ForEach(0..<5) { index in
                RoundedRectangle(cornerRadius: 1).fill(Color.white.opacity(index == 0 ? 0.045 : 0.15 + 0.2 * Double(index))).frame(width: 7, height: 7)
            }
            Text("More")
        }
        Spacer(minLength: 4)
        ForEach(vendors.prefix(6), id: \.self) { vendor in
            HStack(spacing: 3) {
                Circle().fill(UsageColor.provider(vendor)).frame(width: 6, height: 6)
                Text(ProviderID(rawValue: vendor)?.displayName ?? vendor.capitalized).lineLimit(1)
            }
        }
    }
    .font(.system(size: 8)).foregroundStyle(.secondary)
    .help("Logarithmic scale. Hue: the brand behind most tokens, in TaskWraith's model-catalogue accents; unprefixed models use their host's.")
    .accessibilityElement(children: .combine)
}

/// Dense preview for the menu popover and tall dashboard. The detailed page owns exploration.
struct ModelUsageSummaryCard: View {
    @EnvironmentObject private var appState: AppStateStore
    var action: () -> Void

    var body: some View {
        // Only the last day is shown, so only the last day's records are built on each redraw.
        let now = Date()
        let data = ModelUsageInsightData(archive: appState.modelUsage, snapshots: appState.snapshots, since: now.addingTimeInterval(-ModelUsageWindow.day.seconds))
        let ranked = data.busiest(3, window: .day, now: now)
        // The whole card opens the page: a banner can cover its header.
        Button(action: action) {
            GlassCardContainer(style: .panel, accent: ranked.first.map { UsageColor.provider(data.brand(of: $0.source, window: .day, now: now)) } ?? .white, cornerRadius: 16) {
                VStack(alignment: .leading, spacing: 6) {
                    HStack(alignment: .center, spacing: 8) {
                        VStack(alignment: .leading, spacing: 1) {
                            Text("Model usage").font(.subheadline.weight(.bold)).foregroundStyle(.white)
                            Text("24H · tokens · API equivalent, not billed").font(.system(size: 8)).foregroundStyle(.secondary)
                        }
                        Spacer(minLength: 4)
                        if appState.isIndexingModelUsage { ProgressView().controlSize(.mini) }
                        Image(systemName: "chevron.right").font(.system(size: 10, weight: .semibold)).foregroundStyle(.secondary)
                    }
                    if data.sources.isEmpty {
                        Text(appState.isIndexingModelUsage ? "Indexing history…" : "No history yet").font(.system(size: 9)).foregroundStyle(.secondary)
                    } else {
                        ForEach(ranked, id: \.source.id) { source, totals in
                            HStack(spacing: 8) {
                                SourceMark(provider: source.provider, accent: UsageColor.provider(data.brand(of: source, window: .day, now: now)))
                                Text(source.title).font(.system(size: 11, weight: .semibold)).lineLimit(1)
                                Spacer(minLength: 4)
                                Text(ModelUsageFormat.tokens(totals.tokens.total)).font(.system(size: 11, weight: .bold)).monospacedDigit()
                                Text(ModelUsageFormat.estimate(totals)).font(.system(size: 10, weight: .semibold)).monospacedDigit().foregroundStyle(.secondary)
                            }
                        }
                    }
                }.padding(4).frame(maxWidth: .infinity, alignment: .leading)
            }
            .contentShape(RoundedRectangle(cornerRadius: 16))
        }
        .buttonStyle(.plain)
        .accessibilityHint("Opens model history and heatmaps")
    }
}
