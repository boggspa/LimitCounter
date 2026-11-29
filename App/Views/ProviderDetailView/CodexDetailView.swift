import Charts
import SwiftUI

// MARK: - CodexDetailView

// MARK: - Combined Codex Detail

struct CodexDetailView: View {
    let usageSnapshot: QuotaSnapshot
    let telemetrySnapshot: QuotaSnapshot?

    var accent: Color { Color(hex: usageSnapshot.providerID.accentColorHex) }

    var body: some View {
        ZStack {
            LiquidGlassBackdrop(intensity: .settings)

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    GlassCardContainer(style: .header, accent: accent, cornerRadius: 18) {
                        header
                    }

                    Divider().overlay(Color.white.opacity(0.12))

                    if !usageSnapshot.hasContent && telemetrySnapshot?.hasContent != true {
                        GlassCardContainer(style: .panel, accent: accent, cornerRadius: 14) {
                            emptyView
                        }
                    } else {
                        if let telemetrySnapshot, !telemetrySnapshot.signals.isEmpty {
                            signalsSection(telemetrySnapshot.signals)
                        }

                        if !usageSnapshot.windows.isEmpty {
                            windowsSection
                        }

                        if !usageSnapshot.analyticsBuckets.isEmpty {
                            analyticsSection(usageSnapshot.analyticsBuckets)
                        }

                        if let telemetrySnapshot, telemetrySnapshot.statsSectionTitle != nil {
                            statsSection(
                                title: telemetrySnapshot.statsSectionTitle ?? "Telemetry",
                                stats: telemetrySnapshot.stats
                            )
                        }

                        if usageSnapshot.balancesSectionTitle != nil {
                            balancesSection(
                                title: usageSnapshot.balancesSectionTitle ?? "Credits / Balance",
                                balances: usageSnapshot.balances
                            )
                        }

                        if let telemetrySnapshot, telemetrySnapshot.balancesSectionTitle != nil {
                            balancesSection(
                                title: telemetrySnapshot.balancesSectionTitle ?? "Telemetry Balance",
                                balances: telemetrySnapshot.balances
                            )
                        }
                    }

                    GlassCardContainer(style: .panel, accent: accent, cornerRadius: 14) {
                        integrationSection
                    }

                    GlassCardContainer(style: .hud, accent: accent, cornerRadius: 14) {
                        metaSection
                    }
                }
                .padding(10)
            }
        }
        .navigationTitle(usageSnapshot.displayName)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }





    private func statsSection(title: String, stats: [QuotaStat]) -> some View {
        let items: [SnapshotMetricItem] = stats.map {
            SnapshotMetricItem(
                id: $0.id,
                title: $0.label,
                value: $0.valueText,
                subtitle: $0.subtitle
            )
        }

        return VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.bottom, 4)

            GlassCardContainer(style: .panel, accent: accent, cornerRadius: 14) {
                SnapshotMetricListView(items: items, accentColor: accent)
            }
        }
    }

    private func balancesSection(title: String, balances: [QuotaBalance]) -> some View {
        let items: [SnapshotMetricItem] = balances.map {
            SnapshotMetricItem(
                id: $0.id,
                title: $0.label,
                value: $0.valueText,
                subtitle: $0.subtitle ?? $0.resetDate.map { "Resets \($0.countdownString)" }
            )
        }

        return VStack(alignment: .leading, spacing: 6) {
            Text(title)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.bottom, 4)

            GlassCardContainer(style: .panel, accent: accent, cornerRadius: 14) {
                SnapshotMetricListView(items: items, accentColor: accent)
            }
        }
    }

    private var emptyView: some View {
        VStack(spacing: 10) {
            Image(systemName: "tray")
                .font(.title2)
                .foregroundStyle(.secondary)
            Text("No usage data available")
                .foregroundStyle(.secondary)
        }
        .frame(maxWidth: .infinity)
        .padding(.vertical, 20)
    }

    private var integrationSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Integration")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)

            HStack(spacing: 10) {
                Text(usageSnapshot.providerID.integrationStatus.badgeTitle)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(accent.opacity(0.16), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .foregroundStyle(accent)

                Text(usageSnapshot.providerID.configurationTitle)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
            }

            Text(usageSnapshot.providerID.configurationDescription)
                .font(.caption)
                .foregroundStyle(.secondary)

            Text(usageSnapshot.providerID.securityNote)
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private var metaSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Last updated \(latestFetchedAt.relativeString)", systemImage: "clock")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }

    private var latestFetchedAt: Date {
        max(usageSnapshot.fetchedAt, telemetrySnapshot?.fetchedAt ?? usageSnapshot.fetchedAt)
    }
}

