import SwiftUI
import AppKit

#if os(macOS)

// MARK: - MiniQuotaWindowRow

struct MiniQuotaWindowRow: View {
    let window: QuotaWindow
    let providerID: ProviderID
    let accent: Color

    var body: some View {
        let pace = window.pace(providerID: providerID)

        VStack(alignment: .leading, spacing: 3) {
            HStack {
                Text(window.label)
                    .font(.caption.weight(.semibold))
                    .lineLimit(1)
                Spacer(minLength: 8)
                Text(window.leadingValueText)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(usageColor(for: window.fractionUsed, accentColor: accent))
                    .monospacedDigit()
            }

            if window.hasExplicitLimit {
                QuotaProgressBar(fraction: window.fractionUsed, accentColor: accent, height: 5, pace: pace, segmentCount: window.segmentCount(for: providerID))
            }

            HStack {
                Text(window.measurementSummary)
                    .font(.caption2.weight(.medium))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                Spacer(minLength: 8)
                if let pace, pace.shouldSurface {
                    Text(pace.compactStatusText)
                        .font(.caption2.weight(.bold))
                        .foregroundStyle(Color(hex: pace.colorHex))
                        .lineLimit(1)
                }
                if let resetDate = window.resetDate {
                    Text("Resets \(resetDate.countdownString)")
                        .font(.caption2.weight(.medium))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }
            }
        }
    }
}


// MARK: - MiniUsageIntelligenceView

struct MiniUsageIntelligenceView: View {
    let providerID: ProviderID
    let buckets: [UsageAnalyticsBucket]
    let accent: Color
    @ObservedObject private var budgetStore = ProviderMonthlyBudgetStore.shared

    private var model: UsageAnalyticsIntelligence {
        UsageAnalyticsIntelligence(
            buckets: buckets,
            monthlyBudgetUSD: budgetStore.budgetUSD(for: providerID)
        )
    }

    var body: some View {
        let model = model

        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 6) {
                metricPill(title: "Today", value: valueText(model.today), subtitle: subtitleText(model.today))
                metricPill(title: "Projected", value: valueText(model.projectedMonth), subtitle: projectedSubtitle(model))
            }

            if let insight = model.insights.first {
                HStack(alignment: .top, spacing: 7) {
                    Image(systemName: iconName(for: insight))
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(color(for: insight))
                        .frame(width: 16, height: 16)
                    VStack(alignment: .leading, spacing: 1) {
                        Text(insight.title)
                            .font(.caption2.weight(.bold))
                            .foregroundStyle(.primary)
                        Text(insight.message)
                            .font(.caption2.weight(.medium))
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                    }
                    Spacer(minLength: 0)
                }
                .padding(.top, 1)
            }
        }
        .padding(8)
        .background(accent.opacity(0.06), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.white.opacity(0.065), lineWidth: 1)
        )
    }

    private func metricPill(title: String, value: String, subtitle: String) -> some View {
        VStack(alignment: .leading, spacing: 1) {
            Text(title.uppercased())
                .font(.system(size: 8, weight: .bold))
                .foregroundStyle(.tertiary)
            Text(value)
                .font(.caption.weight(.bold))
                .foregroundStyle(accent)
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.72)
            Text(subtitle)
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .padding(.horizontal, 7)
        .padding(.vertical, 5)
        .frame(maxWidth: .infinity, alignment: .leading)
        .background(Color.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 7, style: .continuous))
    }

    private func valueText(_ totals: UsageAnalyticsPeriodTotals) -> String {
        if totals.cost > 0 {
            return formattedMetricValue(totals.cost, unit: "$")
        }
        return totals.tokens.compactString
    }

    private func subtitleText(_ totals: UsageAnalyticsPeriodTotals) -> String {
        if totals.cost > 0, totals.tokens > 0 {
            return "\(totals.tokens.compactString) tokens"
        }
        return "\(totals.requests.compactString) reqs"
    }

    private func projectedSubtitle(_ model: UsageAnalyticsIntelligence) -> String {
        if let budget = model.monthlyBudget {
            return "\(budget.projectedPercentageText) budget"
        }
        return "month"
    }

    private func color(for insight: UsageAnalyticsInsight) -> Color {
        switch insight.severity {
        case .info:
            return accent
        case .warning:
            return .yellow
        case .critical:
            return .red
        }
    }

    private func iconName(for insight: UsageAnalyticsInsight) -> String {
        switch insight.kind {
        case .budgetStatus:
            return "gauge.with.dots.needle.67percent"
        case .projectedMonth:
            return "calendar.badge.clock"
        case .usageSpike:
            return "exclamationmark.triangle.fill"
        case .topModel:
            return "cpu.fill"
        }
    }
}


// MARK: - MiniStatusRow

struct MiniStatusRow: View {
    let title: String
    let systemImage: String
    let color: Color

    var body: some View {
        HStack(spacing: 7) {
            Image(systemName: systemImage)
                .foregroundStyle(color)
            Text(title)
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            Spacer()
        }
        .padding(8)
        .background(Color.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }
}


#endif
