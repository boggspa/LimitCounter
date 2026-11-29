import Charts
import SwiftUI

// MARK: - ProviderDetailView
extension ProviderDetailView {

    var providerHeader: some View {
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
    var statItems: [SnapshotMetricItem] {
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
    struct ResetHistoryRow: Identifiable {
        let id: String
        let title: String
        let detail: String?
        let date: Date
        let systemImage: String
    }
    var resetHistoryRows: [ResetHistoryRow] {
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

}
