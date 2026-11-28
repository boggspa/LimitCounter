import SwiftUI
import AppKit

#if os(macOS)


// MARK: - MenuBarOverviewRow

struct MenuBarOverviewRow: View {
    let snapshot: QuotaSnapshot

    private var accent: Color { Color(hex: snapshot.providerID.accentColorHex) }
    private var window: QuotaWindow? { snapshot.summaryWindows.first }
    @ObservedObject private var budgetStore = ProviderMonthlyBudgetStore.shared
    private var intelligence: UsageAnalyticsIntelligence? {
        guard !snapshot.analyticsBuckets.isEmpty else { return nil }
        return UsageAnalyticsIntelligence(
            buckets: snapshot.analyticsBuckets,
            monthlyBudgetUSD: budgetStore.budgetUSD(for: snapshot.providerID)
        )
    }

    var body: some View {
        let intelligence = intelligence

        HStack(spacing: 8) {
            ProviderBrandIconView(providerID: snapshot.providerID, size: 18)

            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(snapshot.accountDisplayName)
                        .font(.caption.weight(.semibold))
                        .lineLimit(1)
                    Spacer()
                    Text(window?.leadingValueText ?? analyticsValueText(intelligence) ?? statusText)
                        .font(.caption.weight(.bold))
                        .foregroundStyle(snapshot.fetchState == .error ? .red : rowValueColor(intelligence))
                        .monospacedDigit()
                }

                if let window {
                    QuotaProgressBar(
                        fraction: window.fractionUsed,
                        accentColor: accent,
                        height: 4,
                        pace: window.pace(providerID: snapshot.providerID),
                        segmentCount: window.segmentCount(for: snapshot.providerID)
                    )
                } else if let intelligence {
                    HStack(spacing: 4) {
                        Text("Projected month")
                        Spacer(minLength: 8)
                        Text(analyticsTodayText(intelligence))
                            .monospacedDigit()
                    }
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                } else {
                    QuotaProgressBar(
                        fraction: 0,
                        accentColor: accent,
                        height: 4,
                        pace: nil
                    )
                    .opacity(0.35)
                }
            }
        }
    }

    private func rowValueColor(_ intelligence: UsageAnalyticsIntelligence?) -> Color {
        if let window {
            return usageColor(for: window.fractionUsed, accentColor: accent)
        }

        if intelligence != nil {
            return accent
        }

        return usageColor(for: 0, accentColor: accent)
    }

    private func analyticsValueText(_ intelligence: UsageAnalyticsIntelligence?) -> String? {
        guard let intelligence else { return nil }
        if intelligence.projectedMonth.cost > 0 {
            return formattedMetricValue(intelligence.projectedMonth.cost, unit: "$")
        }
        if intelligence.projectedMonth.tokens > 0 {
            return intelligence.projectedMonth.tokens.compactString
        }
        return nil
    }

    private func analyticsTodayText(_ intelligence: UsageAnalyticsIntelligence) -> String {
        if intelligence.today.cost > 0 {
            return "\(formattedMetricValue(intelligence.today.cost, unit: "$")) today"
        }
        return "\(intelligence.today.tokens.compactString) today"
    }

    private var statusText: String {
        switch snapshot.fetchState {
        case .success:
            return "Ready"
        case .error:
            return "Error"
        case .notConfigured:
            return "Setup"
        }
    }
}


#endif
