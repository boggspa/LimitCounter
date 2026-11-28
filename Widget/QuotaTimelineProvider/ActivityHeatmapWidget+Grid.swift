import WidgetKit
import SwiftUI
import AppIntents


// MARK: - ActivityHeatmapGrid

struct ActivityHeatmapGrid: View {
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


// MARK: - ActivityHeatmapBucketKey

struct ActivityHeatmapBucketKey: Hashable {
    let dayStart: Date
    let row: Int
}

