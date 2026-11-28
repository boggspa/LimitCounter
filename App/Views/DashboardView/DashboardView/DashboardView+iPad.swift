import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
#if os(iOS)
import Photos
#endif


// MARK: - DashboardView (extension)

#if os(iOS)
extension DashboardView {
    func shouldUseIPadDashboard(size: CGSize) -> Bool {
        UIDevice.current.userInterfaceIdiom == .pad && size.width >= 860 && size.height >= 560
    }
    var usageMeterCards: [DashboardCardItem] {
        dashboardCards.filter { item in
            if case .heatmap = item { return false }
            return true
        }
    }
    var iPadInsightSnapshots: [QuotaSnapshot] {
        appState.snapshots
            .filter { snapshot in
                snapshot.fetchState == .success
                    && (snapshot.providerID == .codexTelemetry || visibilityStore.isVisible(snapshot.providerID))
                    && (!snapshot.stats.isEmpty || !snapshot.balances.isEmpty || !snapshot.signals.isEmpty)
            }
            .sorted {
                iPadInsightRank(for: $0.providerID) < iPadInsightRank(for: $1.providerID)
            }
    }
    func iPadInsightRank(for providerID: ProviderID) -> Int {
        if providerID == .codexTelemetry { return ProviderCardOrderStore.nonisolatedRank(for: .openai) - 1 }
        return ProviderCardOrderStore.nonisolatedRank(for: providerID)
    }
    func iPadDisplayProvider(for snapshot: QuotaSnapshot) -> ProviderID {
        snapshot.providerID == .codexTelemetry ? .openai : snapshot.providerID
    }
    func iPadAccent(for snapshot: QuotaSnapshot) -> Color {
        Color(hex: iPadDisplayProvider(for: snapshot).accentColorHex)
    }
    func iPadInsightTitle(for snapshot: QuotaSnapshot) -> String {
        snapshot.providerID == .codexTelemetry ? "Codex Telemetry" : snapshot.displayName
    }
    func iPadMetricItems(for snapshot: QuotaSnapshot) -> [SnapshotMetricItem] {
        snapshot.stats.map {
            SnapshotMetricItem(id: $0.id, title: $0.label, value: $0.valueText, subtitle: $0.subtitle)
        }
    }
    func iPadBalanceItems(for snapshot: QuotaSnapshot) -> [SnapshotMetricItem] {
        snapshot.balances.map {
            SnapshotMetricItem(
                id: $0.id,
                title: $0.label,
                value: $0.valueText,
                subtitle: $0.subtitle ?? $0.resetDate.map { "Resets \($0.countdownString)" }
            )
        }
    }
}
#endif
