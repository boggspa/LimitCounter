import SwiftUI
import Charts

/// Model-usage colours: TaskWraith's model-catalogue brand accents, neutral where it has none.

// MARK: - heatCell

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


// MARK: - ModelUsageYearGrid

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


// MARK: - heatColor

func heatColor(_ value: Double, maximum: Double, vendor: String? = nil) -> Color {
    guard value > 0 else { return Color.white.opacity(0.045) }
    let ratio = log1p(value) / log1p(max(1, maximum))
    return UsageColor.provider(vendor).opacity(0.15 + 0.85 * ratio)
}


// MARK: - heatLegend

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

