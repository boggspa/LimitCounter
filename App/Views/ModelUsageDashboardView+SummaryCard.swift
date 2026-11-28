import SwiftUI
import Charts

/// Model-usage colours: TaskWraith's model-catalogue brand accents, neutral where it has none.

// MARK: - ModelUsageSummaryCard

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

