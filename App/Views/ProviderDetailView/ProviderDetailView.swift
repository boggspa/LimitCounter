import Charts
import SwiftUI

// MARK: - ProviderDetailView
struct ProviderDetailView: View {
    let snapshot: QuotaSnapshot
    @ObservedObject private var resetLedger = QuotaResetLedgerStore.shared

    private var accent: Color { Color(hex: snapshot.providerID.accentColorHex) }

    var body: some View {
        ZStack {
            LiquidGlassBackdrop(intensity: .settings)

            ScrollView {
                VStack(alignment: .leading, spacing: 10) {
                    GlassCardContainer(style: .header, accent: accent, cornerRadius: 18) {
                        providerHeader
                    }

                    Divider().overlay(Color.white.opacity(0.12))

                    if !snapshot.hasContent {
                        GlassCardContainer(style: .panel, accent: accent, cornerRadius: 14) {
                            emptyWindowsView
                        }
                    } else {
                        if !snapshot.signals.isEmpty {
                            signalsSection
                        }

                        if !snapshot.windows.isEmpty {
                            windowsSection
                        }

                        if snapshot.resetCredits != nil || !resetHistoryRows.isEmpty {
                            resetsSection
                        }

                        if !snapshot.analyticsBuckets.isEmpty {
                            analyticsSection
                        }

                        if snapshot.statsSectionTitle != nil {
                            statsSection
                        }

                    }

                    if snapshot.balancesSectionTitle != nil {
                        balancesSection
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
        .navigationTitle(snapshot.accountDisplayName)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
    }

    // MARK: - Header

    private var providerHeader: some View {
        HStack(spacing: 8) {
            ProviderBrandIconView(providerID: snapshot.providerID, size: 36)

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    ProviderCardTitleText(title: snapshot.displayName, accentColor: accent)
                    if let badge = snapshot.accountBadgeText {
                        AccountLabelChip(text: badge, accent: accent)
                    }
                }
                if let plan = snapshot.displayPlanName {
                    Text(plan)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            Spacer()
        }
    }

    // MARK: - Windows

    private var statItems: [SnapshotMetricItem] {
        snapshot.stats.map {
            SnapshotMetricItem(
                id: $0.id,
                title: $0.label,
                value: $0.valueText,
                subtitle: $0.subtitle
            )
        }
    }

    // MARK: - Usage limit resets

    /// One row of the resets list: the provider's own history ("Reset
    /// received", "Reset used") merged with the resets the app confirmed.
    private struct ResetHistoryRow: Identifiable {
        let id: String
        let title: String
        let detail: String?
        let date: Date
        let systemImage: String
    }

    private var resetHistoryRows: [ResetHistoryRow] {
        let cutoff = Date().addingTimeInterval(-30 * 24 * 60 * 60)
        var rows: [ResetHistoryRow] = []

        let providerHistory = snapshot.resetCredits?.history ?? []
        for event in providerHistory where event.occurredAt >= cutoff {
            let title: String
            let image: String
            switch event.kind {
            case .granted:
                title = "Reset received"
                image = "ticket"
            case .used:
                title = "Reset used"
                image = "checkmark.seal"
            case .expired:
                title = "Reset expired"
                image = "clock.badge.xmark"
            }
            rows.append(ResetHistoryRow(id: "provider|\(event.id)", title: title, detail: nil, date: event.occurredAt, systemImage: image))
        }

        for event in resetLedger.events(for: snapshot.accountKey) where event.occurredAt >= cutoff {
            guard event.kind != .scheduled else { continue }
            // The provider's own "Reset used" entry already covers a redeemed credit.
            if event.kind == .bankedRedeemed, event.windowLabel == nil, !providerHistory.isEmpty { continue }
            rows.append(
                ResetHistoryRow(
                    id: "ledger|\(event.id)",
                    title: event.kind.title,
                    detail: event.summary,
                    date: event.occurredAt,
                    systemImage: event.kind.systemImageName
                )
            )
        }

        return rows.sorted { $0.date > $1.date }
    }

    private var resetsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Usage Limit Resets")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.bottom, 4)

            GlassCardContainer(style: .panel, accent: accent, cornerRadius: 14) {
                VStack(alignment: .leading, spacing: 8) {
                    if let credits = snapshot.resetCredits {
                        HStack(alignment: .firstTextBaseline, spacing: 8) {
                            Image(systemName: credits.hasAvailableReset ? "ticket.fill" : "ticket")
                                .font(.system(size: 12, weight: .semibold))
                                .foregroundStyle(credits.hasAvailableReset ? accent : Color.secondary)
                            VStack(alignment: .leading, spacing: 2) {
                                Text(credits.statusLine() ?? "No resets banked")
                                    .font(.caption.weight(.semibold))
                                    .foregroundStyle(credits.hasAvailableReset ? accent : Color.primary)
                                if let earned = credits.earnedCount, earned > 0 {
                                    Text(earned == 1 ? "1 reset earned in the last 30 days" : "\(earned) resets earned in the last 30 days")
                                        .font(.caption2)
                                        .foregroundStyle(.secondary)
                                }
                                if credits.hasAvailableReset, let hint = credits.redeemHint {
                                    Text(hint)
                                        .font(.caption2)
                                        .foregroundStyle(.tertiary)
                                        .fixedSize(horizontal: false, vertical: true)
                                }
                            }
                        }
                        if !resetHistoryRows.isEmpty {
                            Divider().overlay(Color.white.opacity(0.08))
                        }
                    }

                    if resetHistoryRows.isEmpty {
                        Text("No resets in the last 30 days")
                            .font(.caption2)
                            .foregroundStyle(.tertiary)
                    } else {
                        ForEach(resetHistoryRows.prefix(12)) { row in
                            HStack(alignment: .firstTextBaseline, spacing: 8) {
                                Image(systemName: row.systemImage)
                                    .font(.system(size: 11, weight: .semibold))
                                    .foregroundStyle(accent)
                                    .frame(width: 14)
                                VStack(alignment: .leading, spacing: 1) {
                                    Text(row.title)
                                        .font(.caption.weight(.medium))
                                    if let detail = row.detail, !detail.isEmpty {
                                        Text(detail)
                                            .font(.caption2)
                                            .foregroundStyle(.secondary)
                                            .lineLimit(2)
                                    }
                                }
                                Spacer(minLength: 8)
                                Text(row.date.formatted(date: .abbreviated, time: .shortened))
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                                    .monospacedDigit()
                            }
                        }
                    }
                }
            }
        }
    }

    private var windowsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Usage Windows")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.bottom, 4)

            ForEach(snapshot.windows) { window in
                GlassCardContainer(style: .panel, accent: accent, cornerRadius: 14) {
                    QuotaWindowRow(window: window, accentColor: accent, providerID: snapshot.providerID)
                }
            }
        }
    }

    private var analyticsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Analytics")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.bottom, 4)

            GlassCardContainer(style: .panel, accent: accent, cornerRadius: 14) {
                UsageAnalyticsOverviewView(providerID: snapshot.providerID, buckets: snapshot.analyticsBuckets, accent: accent)
            }
        }
    }

    private var signalsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text("Recent Changes")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.bottom, 4)

            GlassCardContainer(style: .panel, accent: accent, cornerRadius: 14) {
                VStack(spacing: 8) {
                    ForEach(snapshot.signals) { signal in
                        SnapshotSignalNotice(signal: signal, accentColor: accent)
                    }
                }
            }
        }
    }

    private var statsSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(snapshot.statsSectionTitle ?? "Periodic Usage")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.bottom, 4)

            GlassCardContainer(style: .panel, accent: accent, cornerRadius: 14) {
                SnapshotMetricListView(items: statItems, accentColor: accent)
            }
        }
    }

    private var balancesSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(snapshot.balancesSectionTitle ?? "Extra Balance / Credits")
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(.secondary)
                .padding(.bottom, 4)

            GlassCardContainer(style: .panel, accent: accent, cornerRadius: 14) {
                SnapshotBalanceListView(snapshot: snapshot, accentColor: accent)
            }
        }
    }

    private var emptyWindowsView: some View {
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
                Text(snapshot.providerID.integrationStatus.badgeTitle)
                    .font(.caption.weight(.semibold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(accent.opacity(0.16), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                    .foregroundStyle(accent)

                Text(snapshot.providerID.configurationTitle)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
            }

            Text(snapshot.providerID.configurationDescription)
                .font(.caption)
                .foregroundStyle(.secondary)

            Text(snapshot.providerID.securityNote)
                .font(.caption)
                .foregroundStyle(.tertiary)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    // MARK: - Meta

    private var metaSection: some View {
        VStack(alignment: .leading, spacing: 6) {
            Label("Last updated \(snapshot.fetchedAt.relativeString)", systemImage: "clock")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
    }
}



