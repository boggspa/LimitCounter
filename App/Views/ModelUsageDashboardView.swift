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








