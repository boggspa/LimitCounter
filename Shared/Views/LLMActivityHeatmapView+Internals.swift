import SwiftUI

extension LLMActivityHeatmapView {

    func dateFor(column: Int) -> Date {
        let now = Calendar.current.startOfDay(for: Date())
        return Calendar.current.date(byAdding: .day, value: -(columns - 1 - column), to: now)!
    }
    func eventsFor(column: Int, row: Int) -> [UsageEvent] {
        let dayStart = Calendar.current.startOfDay(for: dateFor(column: column))
        let key = HeatmapBucketKey(dayStart: dayStart, row: row)
        return bucketMap[key] ?? []
    }
    var summaryHeader: some View {
        HStack(alignment: .center) {
            VStack(alignment: .leading, spacing: 1) {
                Text("Activity")
                    .font(.subheadline.weight(.bold))
                    .foregroundStyle(.white)

                Text("Last 30 days • 2h intervals")
                    .font(.system(size: 8))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            let totals = tokenTotals()
            if totals.thirtyDay > 0 {
                HStack(spacing: 4) {
                    tokenPill(value: totals.today, label: "today")
                    tokenPill(value: totals.sevenDay, label: "7D")
                    tokenPill(value: totals.thirtyDay, label: "30D")
                }
            }
        }
    }
    func tokenPill(value: Double, label: String) -> some View {
        Text("\(value.compactString) \(label)")
            .font(.system(size: 9, weight: .semibold))
            .lineLimit(1)
            .minimumScaleFactor(0.82)
            .foregroundStyle(ProGlassTheme.accent)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(ProGlassTheme.accent.opacity(0.12), in: Capsule())
    }
    var timeLabels: some View {
        VStack(alignment: .trailing, spacing: 2) {
            ForEach(0..<rows, id: \.self) { row in
                Text("\(row * 2)h")
                    .font(.system(size: 6))
                    .foregroundStyle(.tertiary)
                    .frame(height: 7)
            }
        }
        .padding(.top, 2)
    }
    var gridContent: some View {
        HStack(spacing: 2) {
            ForEach(0..<columns, id: \.self) { col in
                VStack(spacing: 2) {
                    ForEach(0..<rows, id: \.self) { row in
                        let events = eventsFor(column: col, row: row)
                        let description = cellDescription(events, day: dateFor(column: col), hour: row * 2)
                        heatmapCell(events: events)
                            .help(description)
                            .accessibilityLabel(description)
                    }

                    if col % 5 == 0 || col == columns - 1 {
                        Text(dayAbbreviation(for: dateFor(column: col)))
                            .font(.system(size: 5))
                            .foregroundStyle(.tertiary)
                            .padding(.top, 1)
                    } else {
                        Spacer().frame(height: 6)
                    }
                }
            }
        }
    }
    @ViewBuilder
    func heatmapCell(events: [UsageEvent]) -> some View {
        let color = colorForEvents(events)
        let intensity = intensityForEvents(events)

        RoundedRectangle(cornerRadius: 1.5, style: .continuous)
            .fill(color.opacity(intensity))
            .frame(width: 7, height: 7)
            .overlay(
                RoundedRectangle(cornerRadius: 1.5, style: .continuous)
                    .stroke(Color.white.opacity(0.03), lineWidth: 0.3)
            )
    }
    func cellDescription(_ events: [UsageEvent], day: Date, hour: Int) -> String {
        let interval = String(format: "%02d:00–%02d:00", hour, hour + 2)
        let totals = Dictionary(grouping: events, by: { eventToProvider[$0.id] }).compactMap { host, events -> String? in
            guard let host else { return nil }
            let total = events.compactMap(\.tokens).reduce(0, +)
            return total > 0 ? "\(host.displayName) \(total.compactString) tokens" : "\(host.displayName) activity"
        }.sorted()
        return ([day.formatted(date: .abbreviated, time: .omitted), interval] + (totals.isEmpty ? ["No activity"] : totals)).joined(separator: " · ")
    }
    func intensityForEvents(_ events: [UsageEvent]) -> Double {
        guard !events.isEmpty else { return 0.04 }
        let totalTokens = events.compactMap(\.tokens).reduce(0, +)

        if totalTokens == 0 {
            // For providers that only emit "activity" buckets without token estimates,
            // fall back to event density so the heatmap still shows meaningful intensity.
            if events.count < 2 { return 0.2 }
            if events.count < 4 { return 0.35 }
            if events.count < 8 { return 0.5 }
            if events.count < 16 { return 0.65 }
            return 0.8
        }
        if totalTokens < 100 { return 0.4 }
        if totalTokens < 500 { return 0.6 }
        if totalTokens < 2000 { return 0.8 }
        return 1.0
    }
    func colorForEvents(_ events: [UsageEvent]) -> Color {
        guard !events.isEmpty else { return Color.white.opacity(0.1) }

        // Cells wear the TaskWraith catalogue accent of the brand behind their tokens,
        // the same one the model usage page shows for those models.
        var providerWeights: [String: Double] = [:]
        for event in events {
            let weight = event.tokens ?? 100
            let host = eventToProvider[event.id] ?? .openai
            providerWeights[ModelUsageDisplayIdentity.provider(model: event.model, source: host.rawValue), default: 0] += weight
        }

        guard !providerWeights.isEmpty else { return ProGlassTheme.accent }
        let totalWeight = providerWeights.values.reduce(0, +)
        let accent = { (brand: String) in TaskWraithBranding.hex(for: brand).map { Color(hex: $0) } ?? Color.white.opacity(0.55) }

        let sorted = providerWeights.sorted { $0.value == $1.value ? $0.key < $1.key : $0.value > $1.value }
        let c1 = accent(sorted[0].key)

        if sorted.count > 1 && (sorted[1].value / totalWeight) > 0.2 {
            let c2 = accent(sorted[1].key)
            let ratio = sorted[1].value / (sorted[0].value + sorted[1].value)
            return c1.lerp(to: c2, amount: CGFloat(ratio))
        }

        return c1
    }
    func tokenTotals() -> HeatmapTokenTotals {
        let calendar = Calendar.current
        let todayStart = calendar.startOfDay(for: Date())
        let sevenDayStart = calendar.date(byAdding: .day, value: -6, to: todayStart) ?? todayStart
        let thirtyDayStart = calendar.date(byAdding: .day, value: -(columns - 1), to: todayStart) ?? todayStart

        var today = 0.0
        var sevenDay = 0.0
        var thirtyDay = 0.0

        for event in allEvents {
            guard let tokens = event.tokens, tokens > 0, event.timestamp >= thirtyDayStart else {
                continue
            }

            thirtyDay += tokens
            if event.timestamp >= sevenDayStart {
                sevenDay += tokens
            }
            if event.timestamp >= todayStart {
                today += tokens
            }
        }

        return HeatmapTokenTotals(today: today, sevenDay: sevenDay, thirtyDay: thirtyDay)
    }
    func dayAbbreviation(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateFormat = "d/M"
        return formatter.string(from: date)
    }
    static func bucketKey(for date: Date, calendar: Calendar) -> HeatmapBucketKey {
        let dayStart = calendar.startOfDay(for: date)
        let hour = calendar.component(.hour, from: date)
        let row = max(0, min(11, hour / 2))
        return HeatmapBucketKey(dayStart: dayStart, row: row)
    }
}
