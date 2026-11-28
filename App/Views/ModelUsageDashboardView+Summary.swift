import SwiftUI
import Charts

/// Model-usage colours: TaskWraith's model-catalogue brand accents, neutral where it has none.

// MARK: - ModelUsageDashboardView (extension)

extension ModelUsageDashboardView {
    func summary(_ source: ModelUsageInsightSource, totals: ModelUsageInsightTotals, models: Int, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                SourceMark(provider: source.provider, accent: accent)
                Text(source.title).font(.system(size: 13, weight: .bold)).lineLimit(1)
                Spacer(minLength: 4)
                Text("\(window.rawValue) · \(models) \(models == 1 ? "model" : "models")").font(stackCaption).foregroundStyle(.secondary).lineLimit(1)
            }
            let observed = [source.first, source.last].compactMap { $0?.formatted(date: .abbreviated, time: .omitted) }
            Text(([source.detail] + (observed.isEmpty ? [] : [observed.joined(separator: " – ")])).joined(separator: " · "))
                .font(.system(size: 9)).foregroundStyle(.secondary).lineLimit(2)
            if let issue = source.issue { Text(issue).font(.system(size: 9)).foregroundStyle(.orange) }
            if totals.inferredTokens > 0 {
                StackRow(label: "Measured tokens", value: ModelUsageFormat.tokens(totals.measuredTokens))
                StackRow(label: "Estimated tokens", detail: "inferred, not reported", value: ModelUsageFormat.tokens(totals.inferredTokens))
            } else {
                StackRow(label: "Tokens", value: ModelUsageFormat.tokens(totals.tokens.total))
            }
            StackRow(label: "Requests", detail: totals.runs <= 0 || totals.runs >= totals.requests ? nil : "incl. \(ModelUsageFormat.tokens(totals.runs)) whole runs",
                     value: ModelUsageFormat.requests(totals.requests, runs: totals.runs))
            StackRow(label: "Cache hits", detail: "of prompt tokens", value: totals.cacheShare.formatted(.percent.precision(.fractionLength(1))))
            StackRow(label: "API equivalent", detail: estimateFootnote(totals), value: ModelUsageFormat.estimate(totals), valueColor: accent)
            if let cost = totals.actualUSD {
                StackRow(label: "Reported spend", detail: "billed by provider", value: ModelUsageFormat.money(cost))
            }
            if let cost = totals.reportedEstimateUSD {
                StackRow(label: "Card estimate", detail: "card's method · not billed", value: ModelUsageFormat.money(cost))
            }
        }
        .help("Blank cells mean no recorded usage, not proof of no activity.")
    }
    func summaryAll(_ totals: ModelUsageInsightTotals, accent: Color) -> some View {
        VStack(alignment: .leading, spacing: 5) {
            HStack(spacing: 8) {
                Text("All sources").font(.system(size: 13, weight: .bold))
                Spacer(minLength: 4)
            }
            StackRow(label: "Total tokens", value: ModelUsageFormat.tokens(totals.tokens.total))
            StackRow(label: "Prompt incl. cache", value: ModelUsageFormat.tokens(totals.tokens.prompt))
            StackRow(label: "Output", value: ModelUsageFormat.tokens(totals.tokens.output))
            StackRow(label: "Fresh input", value: ModelUsageFormat.tokens(totals.tokens.input))
            StackRow(label: "Cache read", value: ModelUsageFormat.tokens(totals.tokens.cacheRead))
            StackRow(label: "Cache write", value: ModelUsageFormat.tokens(totals.tokens.cacheWrite))
            if totals.inferredTokens > 0 {
                StackRow(label: "Inferred", detail: "estimated, not reported", value: ModelUsageFormat.tokens(totals.inferredTokens))
            }
            StackRow(label: "Requests", detail: totals.runs <= 0 || totals.runs >= totals.requests ? nil : "incl. \(ModelUsageFormat.tokens(totals.runs)) whole runs",
                     value: ModelUsageFormat.requests(totals.requests, runs: totals.runs))
            StackRow(label: "Runs", value: ModelUsageFormat.tokens(totals.runs))
            StackRow(label: "API equivalent", detail: estimateFootnote(totals), value: ModelUsageFormat.estimate(totals), valueColor: accent)
            StackRow(label: "Reported spend", detail: "billed by providers", value: ModelUsageFormat.money(totals.actualUSD))
            StackRow(label: "Cache share", value: totals.cacheShare.formatted(.percent.precision(.fractionLength(1))))
            StackRow(label: "Coverage", value: totals.coverage.formatted(.percent.precision(.fractionLength(1))))
            StackRow(label: "Range coverage", value: totals.rangeCoverage.formatted(.percent.precision(.fractionLength(1))))
            StackRow(label: "Measured tokens", value: ModelUsageFormat.tokens(totals.measuredTokens))
            Text("All sources · \(window.rawValue) · sources may overlap").font(.system(size: 9)).foregroundStyle(.secondary)
        }
        .help("Blank cells mean no recorded usage, not proof of no activity.")
    }
    func estimateFootnote(_ totals: ModelUsageInsightTotals) -> String {
        let percent = FloatingPointFormatStyle<Double>.Percent().precision(.fractionLength(0))
        var text = "not billed · \(totals.coverage.formatted(percent)) exact"
        if totals.rangedTokens > 0 { text += " · \(totals.rangeCoverage.formatted(percent)) bounded" }
        return text
    }
    func tokenMix(_ totals: ModelUsageInsightTotals, accent: Color) -> some View {
        let parts: [(String, Double, Color)] = [
            ("Fresh input", totals.tokens.input, accent), ("Cache read", totals.tokens.cacheRead, accent.opacity(0.55)),
            ("Cache write", totals.tokens.cacheWrite, accent.opacity(0.3)), ("Output", totals.tokens.output, Color.white.opacity(0.8))
        ] + (totals.tokens.unsplit > 0 ? [("Breakdown unavailable", totals.tokens.unsplit, Color.gray.opacity(0.45))] : [])
        return StackSection(title: "Token mix", caption: "\(window.rawValue) · reasoning within output") {
            GeometryReader { geometry in
                let shown = parts.filter { $0.1 > 0 }
                let gaps = CGFloat(2 * max(0, shown.count - 1))
                HStack(spacing: 2) {
                    ForEach(shown.indices, id: \.self) { index in
                        Rectangle().fill(shown[index].2)
                            .frame(width: max(1, (geometry.size.width - gaps) * shown[index].1 / max(1, totals.tokens.total)))
                    }
                }.clipShape(Capsule())
            }.frame(height: 4).accessibilityHidden(true)
            LazyVGrid(columns: [GridItem(.flexible(), spacing: 14), GridItem(.flexible())], alignment: .leading, spacing: 3) {
                ForEach(parts.indices, id: \.self) { index in
                    HStack(spacing: 5) {
                        Circle().fill(parts[index].2).frame(width: 6, height: 6)
                        Text(parts[index].0).font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary).lineLimit(1)
                        Spacer(minLength: 4)
                        Text(ModelUsageFormat.tokens(parts[index].1)).font(.system(size: 10, weight: .bold)).monospacedDigit()
                    }
                }
            }
            if totals.tokens.reasoning > 0 || totals.tokens.unsplit > 0 {
                Text([totals.tokens.reasoning > 0 ? "\(ModelUsageFormat.tokens(totals.tokens.reasoning)) reasoning in output" : nil,
                      totals.tokens.unsplit > 0 ? "total-only records priced as a range" : nil].compactMap { $0 }.joined(separator: " · "))
                    .font(.system(size: 9)).foregroundStyle(.secondary)
            }
        }
    }
}
