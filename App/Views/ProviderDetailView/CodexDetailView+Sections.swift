import Charts
import SwiftUI

// MARK: - CodexDetailView

// MARK: - Combined Codex Detail

extension CodexDetailView {

    var header: some View {
        HStack(spacing: 8) {
            ProviderBrandIconView(providerID: usageSnapshot.providerID, size: 36)

            VStack(alignment: .leading, spacing: 2) {
                ProviderCardTitleText(title: usageSnapshot.displayName, accentColor: accent)
                if let plan = usageSnapshot.displayPlanName {
                    Text(plan)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if telemetrySnapshot != nil {
                    Text("Usage + Telemetry")
                        .font(.caption2.weight(.semibold))
                        .foregroundStyle(.tertiary)
                }
            }
            Spacer()
        }
    }
    var windowsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Usage Windows")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.bottom, 4)

            ForEach(usageSnapshot.windows) { window in
                GlassCardContainer(style: .panel, accent: accent, cornerRadius: 14) {
                    QuotaWindowRow(window: window, accentColor: accent, providerID: usageSnapshot.providerID)
                }
            }
        }
    }
    func analyticsSection(_ buckets: [UsageAnalyticsBucket]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Analytics")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.bottom, 4)

            GlassCardContainer(style: .panel, accent: accent, cornerRadius: 14) {
                UsageAnalyticsOverviewView(providerID: usageSnapshot.providerID, buckets: buckets, accent: accent)
            }
        }
    }
    func signalsSection(_ signals: [QuotaSignal]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Recent Changes")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.bottom, 4)

            GlassCardContainer(style: .panel, accent: accent, cornerRadius: 14) {
                VStack(spacing: 8) {
                    ForEach(signals) { signal in
                        SnapshotSignalNotice(signal: signal, accentColor: accent)
                    }
                }
            }
        }
    }
}
