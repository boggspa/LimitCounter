import SwiftUI
import Charts

/// Model-usage colours: TaskWraith's model-catalogue brand accents, neutral where it has none.

// MARK: - ModelUsageDashboardView (extension)

extension ModelUsageDashboardView {
    func perSourceBody(data: ModelUsageInsightData, source: ModelUsageInsightSource, totals: ModelUsageInsightTotals,
                               entries: [ModelUsageInsightEntry], chartRows: [ModelUsageRollup], now: Date, accent: Color) -> some View {
        Group {
            StackCard(accent: accent) {
                summary(source, totals: totals, models: Set(entries.filter { $0.tokens.total > 0 }.map(\.model)).count, accent: accent)
                StackDivider()
                tokenMix(totals, accent: accent)
                StackDivider()
                models(data, source: source.id, now: now)
                if let snapshot = appState.snapshots.first(where: { $0.providerID == source.provider }) {
                    StackDivider()
                    quota(snapshot)
                }
            }
            StackCard(accent: accent) { windows(data, source: source.id, now: now) }
            StackCard(accent: accent) {
                ModelUsageTokenChart(rows: chartRows, window: window, now: now, aggregate: false)
                StackDivider()
                if source.local {
                    ModelUsageActivityGrid(rows: chartRows, now: now)
                } else {
                    Text("Provider buckets · two-hour activity needs local logs").font(.system(size: 9)).foregroundStyle(.secondary)
                }
                StackDivider()
                ModelUsageYearGrid(rows: chartRows, now: now)
            }
        }
    }
    func aggregateBody(data: ModelUsageInsightData, totals: ModelUsageInsightTotals, chartRows: [ModelUsageRollup],
                               now: Date, hasLocal: Bool, accent: Color) -> some View {
        Group {
            StackCard(accent: accent) {
                summaryAll(totals, accent: accent)
                StackDivider()
                tokenMix(totals, accent: accent)
                StackDivider()
                models(data, source: "", now: now)
            }
            // The windows card totals one source per cell; the aggregate mixes exact and ranged records, so the cell totals cannot be priced uniformly.
            StackCard(accent: accent) {
                ModelUsageTokenChart(rows: chartRows, window: window, now: now, aggregate: true)
                StackDivider()
                if hasLocal {
                    let activityRows = chartRows.filter { row in
                        (data.sources.first { $0.id == row.source }?.local == true) || row.seconds <= 7200
                    }
                    ModelUsageActivityGrid(rows: activityRows, now: now)
                } else {
                    Text("Provider buckets · two-hour activity needs local logs").font(.system(size: 9)).foregroundStyle(.secondary)
                }
                StackDivider()
                ModelUsageYearGrid(rows: chartRows, now: now)
            }
        }
    }
    func controls(data: ModelUsageInsightData, source: String) -> some View {
        ViewThatFits(in: .horizontal) {
            HStack(spacing: 6) {
                sourceMenu(data: data)
                modelMenu(data: data, source: source)
                Spacer(minLength: 4)
                windowPicker
            }
            VStack(alignment: .leading, spacing: 5) {
                HStack(spacing: 6) {
                    sourceMenu(data: data)
                    modelMenu(data: data, source: source)
                }
                windowPicker
            }
            VStack(alignment: .leading, spacing: 5) {
                sourceMenu(data: data)
                modelMenu(data: data, source: source)
                windowPicker
            }
        }
        .controlSize(.small)
        .help("All sources adds every retained record; overlapping sources may count the same requests more than once. Pick a source for its own accounting.")
    }
    func sourceMenu(data: ModelUsageInsightData) -> some View {
        Picker("Source", selection: $selectedSource) {
            Text("All sources").tag("")
            ForEach(data.sources) { Text($0.title).tag($0.id) }
        }.pickerStyle(.menu).labelsHidden().fixedSize()
    }
    func modelMenu(data: ModelUsageInsightData, source: String) -> some View {
        Picker("Model", selection: $selectedModel) {
            Text("All models").tag("")
            ForEach(Array(Set(data.entries.filter { (source.isEmpty || $0.source == source) && $0.tokens.total > 0 }.map(\.model))).sorted(), id: \.self) {
                Text($0).tag($0)
            }
        }.pickerStyle(.menu).labelsHidden().fixedSize()
    }
}
