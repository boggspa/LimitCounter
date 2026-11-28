import SwiftUI
import Charts

/// Model-usage colours: TaskWraith's model-catalogue brand accents, neutral where it has none.

// MARK: - SourceMark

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


// MARK: - ModelUsageTokenChart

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

