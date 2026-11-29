import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
#if os(iOS)
import Photos
#endif


// MARK: - DashboardView (extension)

extension DashboardView {

    func routeForProvider(_ providerID: ProviderID) -> DashboardRoute? {
        routeForAccount(.primary(providerID))
    }
    func routeForAccount(_ account: ProviderAccountKey) -> DashboardRoute? {
        guard let snapshot = appState.snapshots.first(where: { $0.accountKey == account }) else { return nil }

        if account == .primary(.openai),
           let telemetrySnapshot = appState.snapshots.first(where: { $0.providerID == .codexTelemetry && $0.fetchState == .success && $0.hasContent }) {
            return .codexCombined(usageSnapshot: snapshot, telemetrySnapshot: telemetrySnapshot)
        }

        return .provider(snapshot)
    }
    func openPendingAccountRoute() {
        guard let account = appState.pendingDeepLinkAccountKey,
              let route = routeForAccount(account) else { return }
        navigationPath = NavigationPath()
        navigationPath.append(route)
        appState.pendingDeepLinkAccountKey = nil
    }
    var lastSyncText: String {
        if appState.isSyncing {
            return "Refreshing now"
        }
        if let lastSyncDate = appState.lastSyncDate {
            return "Updated \(lastSyncDate.relativeString)"
        }
        return "Awaiting first refresh"
    }
}
