import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
#if os(iOS)
import Photos
#endif


// MARK: - DashboardCardItem

enum DashboardCardItem: Identifiable {
    case snapshot(QuotaSnapshot)
    case combinedCodex(usageSnapshot: QuotaSnapshot, telemetrySnapshot: QuotaSnapshot)
    case heatmap(snapshots: [QuotaSnapshot], modelUsage: ModelUsageArchive)

    /// Per account: two accounts of one provider are two cards, and a
    /// shared id made SwiftUI draw one account's card in both places.
    var id: String {
        orderKey.rawValue
    }

    /// What the card is called, for its grip and its phantom.
    var title: String {
        switch self {
        case .snapshot(let snapshot):
            return snapshot.accountDisplayName
        case .combinedCodex(let usageSnapshot, _):
            return usageSnapshot.accountDisplayName
        case .heatmap:
            return "Activity"
        }
    }

    /// The account the card belongs to, which is also its place in the order.
    var orderKey: ProviderAccountKey {
        switch self {
        case .snapshot(let snapshot):
            return snapshot.providerID == .codexTelemetry ? .primary(.openai) : snapshot.accountKey
        case .combinedCodex(let usageSnapshot, _):
            return usageSnapshot.accountKey
        case .heatmap:
            return .primary(.heatmap)
        }
    }

    var navigationRoute: DashboardRoute? {
        switch self {
        case .snapshot(let snapshot):
            return .provider(snapshot)
        case .combinedCodex(let usageSnapshot, let telemetrySnapshot):
            return .codexCombined(usageSnapshot: usageSnapshot, telemetrySnapshot: telemetrySnapshot)
        case .heatmap:
            return .modelUsage
        }
    }

    @ViewBuilder
    func cardView(isRefreshing: Bool) -> some View {
        switch self {
        case .snapshot(let snapshot):
            QuotaCardView(snapshot: snapshot, isRefreshing: isRefreshing)
        case .combinedCodex(let usageSnapshot, let telemetrySnapshot):
            CodexOverviewCardView(
                usageSnapshot: usageSnapshot,
                telemetrySnapshot: telemetrySnapshot,
                isRefreshing: isRefreshing
            )
        case .heatmap(let snapshots, let modelUsage):
            LLMActivityHeatmapView(snapshots: snapshots, modelUsage: modelUsage)
        }
    }
}


// MARK: - DashboardRoute

enum DashboardRoute: Hashable {
    case modelUsage
    case provider(_ snapshot: QuotaSnapshot)
    case codexCombined(usageSnapshot: QuotaSnapshot, telemetrySnapshot: QuotaSnapshot)
}

