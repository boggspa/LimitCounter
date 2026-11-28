import SwiftUI
import Charts

/// Model-usage colours: TaskWraith's model-catalogue brand accents, neutral where it has none.

// MARK: - ModelUsageDashboardView (extension)

extension ModelUsageDashboardView {
    func models(_ data: ModelUsageInsightData, source: String, now: Date) -> some View {
        let rows = data.selected(source: source, window: window, now: now)
        let groups = Dictionary(grouping: rows.filter { $0.tokens.total > 0 }, by: \.model)
            .map { (model: $0.key, rows: $0.value, total: ModelUsageInsightTotals($0.value)) }
            .sorted { $0.total.tokens.total > $1.total.tokens.total }
        let total = rows.reduce(0) { $0 + $1.tokens.total }
        return StackSection(title: "Models", caption: "\(window.rawValue) · share of selection") {
            ForEach(groups, id: \.model) { item in
                // Aggregate: pick the source behind most of this model's tokens so each row wears a meaningful hue.
                let dominant = Dictionary(grouping: item.rows, by: \.source)
                    .mapValues { group in group.reduce(0) { $0 + $1.tokens.total } }
                    .sorted { lhs, rhs in
                        if lhs.value != rhs.value { return lhs.value > rhs.value }
                        return lhs.key < rhs.key
                    }
                    .first?.key ?? source
                let color = UsageColor.provider(ModelUsageDisplayIdentity.provider(model: item.model, source: dominant))
                let share = item.total.tokens.total / max(1, total)
                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 8) {
                        Circle().fill(color).frame(width: 6, height: 6)
                        Text(item.model).font(.system(size: 11, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.85)
                        Spacer(minLength: 6)
                        Text(ModelUsageFormat.estimate(item.total)).font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
                        Text(ModelUsageFormat.tokens(item.total.tokens.total)).font(.system(size: 11, weight: .bold)).monospacedDigit()
                            .frame(minWidth: 42, alignment: .trailing)
                    }
                    StackBar(fraction: share, color: color)
                }
                .help("\(share.formatted(.percent.precision(.fractionLength(1)))) of selection · \(ModelUsageFormat.tokens(item.total.tokens.prompt)) in incl. cache · \(ModelUsageFormat.tokens(item.total.tokens.output)) out · \(ModelUsageFormat.requests(item.total.requests, runs: item.total.runs))")
            }
            if groups.isEmpty { Text("No model tokens in this window").font(.system(size: 9)).foregroundStyle(.secondary) }
            DisclosureGroup("Compare sources") {
                ForEach(data.sources) { item in
                    let totals = ModelUsageInsightTotals(data.selected(source: item.id, window: window, now: now))
                    HStack(spacing: 8) {
                        SourceMark(provider: item.provider, accent: UsageColor.provider(data.brand(of: item, window: window, now: now)))
                        Text(item.title).font(.system(size: 10, weight: .semibold)).lineLimit(1)
                        Spacer(minLength: 4)
                        Text(ModelUsageFormat.estimate(totals)).font(.system(size: 10, weight: .medium)).monospacedDigit().foregroundStyle(.secondary)
                        Text(ModelUsageFormat.tokens(totals.tokens.total)).font(.system(size: 10, weight: .bold)).monospacedDigit()
                    }
                }
                Text("Sources can overlap; the totals above add them as-is.").font(.system(size: 9)).foregroundStyle(.secondary)
            }.font(.system(size: 10, weight: .semibold))
        }
    }
    func quota(_ snapshot: QuotaSnapshot) -> some View {
        let color = UsageColor.provider(snapshot.providerID.rawValue)
        return StackSection(title: "Quota", caption: snapshot.displayName) {
            if snapshot.summaryWindows.isEmpty {
                Text("No quota windows reported").font(.system(size: 9)).foregroundStyle(.secondary)
            }
            ForEach(snapshot.compactSummaryWindows) { quota in
                VStack(alignment: .leading, spacing: 3) {
                    StackRow(label: quota.label, detail: quota.resetDate.map { "Resets \($0.absoluteResetString)" }, value: quota.leadingValueText)
                    if quota.total != nil { StackBar(fraction: quota.fractionUsed, color: color) }
                }
            }
            if !snapshot.stats.isEmpty {
                DisclosureGroup("More telemetry (\(snapshot.stats.count))") {
                    ForEach(snapshot.stats) { stat in
                        StackRow(label: stat.label, value: "\(ModelUsageFormat.tokens(stat.value)) \(stat.unit)")
                    }
                }.font(.system(size: 10, weight: .semibold))
            }
        }
    }
    func windows(_ data: ModelUsageInsightData, source: String, now: Date) -> some View {
        let byModel = Dictionary(grouping: data.entries.filter { $0.source == source && $0.tokens.total > 0 && $0.end > now.addingTimeInterval(-90 * 86400) }, by: \.model)
        let models = byModel.keys.sorted()
        return StackSection(title: "Windows", caption: "tokens · API equivalent") {
            ScrollView(.horizontal, showsIndicators: false) {
                Grid(alignment: .leading, horizontalSpacing: 10, verticalSpacing: 5) {
                    GridRow {
                        Text("Model").frame(width: 140, alignment: .leading)
                        ForEach(ModelUsageWindow.allCases) { Text($0.rawValue).frame(width: 72, alignment: .trailing) }
                    }.font(stackCaption).foregroundStyle(.secondary)
                    ForEach(models, id: \.self) { model in
                        GridRow(alignment: .top) {
                            VStack(alignment: .leading, spacing: 0) {
                                Text(model).font(.system(size: 11, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.8)
                                if model == "Unknown model" { Text("Unattributed").font(.system(size: 9)).foregroundStyle(.orange) }
                            }.frame(width: 140, alignment: .leading)
                            ForEach(ModelUsageWindow.allCases) { period in
                                let rows = (byModel[model] ?? []).filter { ModelUsageInsightData.contains($0, window: period, now: now) }
                                let totals = ModelUsageInsightTotals(rows)
                                VStack(alignment: .trailing, spacing: 0) {
                                    Text(rows.isEmpty ? "—" : ModelUsageFormat.tokens(totals.tokens.total)).font(.system(size: 11, weight: .bold))
                                    Text(ModelUsageFormat.estimate(totals)).font(.system(size: 9)).foregroundStyle(.secondary)
                                }.monospacedDigit().frame(width: 72, alignment: .trailing)
                            }
                        }
                    }
                }
            }
            .help("Local windows have five-minute boundaries. Provider buckets wider than a window are omitted; a dash means unavailable. Estimates can be partial when models or request tiers are unknown.")
        }
    }
}
