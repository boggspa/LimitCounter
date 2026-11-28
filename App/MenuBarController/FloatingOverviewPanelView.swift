import SwiftUI
import AppKit

#if os(macOS)


// MARK: - FloatingOverviewPanelView

struct FloatingOverviewPanelView: View {
    @ObservedObject var appState: AppStateStore
    @StateObject private var panelStore = PinnedPanelStore.shared

    private var snapshots: [QuotaSnapshot] {
        let selected = panelStore.state(kind: .overview).selectedOverviewProviderIDs
        let candidates = appState.visibleSnapshots
            .filter { $0.providerID.isUserFacingInProviderLists && $0.hasContent }
            .sorted {
                ProviderCardOrderStore.nonisolatedRank(for: $0.providerID) < ProviderCardOrderStore.nonisolatedRank(for: $1.providerID)
            }

        let preferred = selected.compactMap { id in candidates.first { $0.providerID == id } }
        return Array((preferred.isEmpty ? candidates : preferred).prefix(4))
    }

    var body: some View {
        FloatingPanelShell(accent: ProGlassTheme.accent) {
            VStack(alignment: .leading, spacing: 10) {
                FloatingPanelHeader(title: "Limit Counter", subtitle: appState.isSyncing ? "Refreshing" : lastUpdatedText, providerID: nil)

                VStack(spacing: 8) {
                    ForEach(snapshots) { snapshot in
                        MenuBarOverviewRow(snapshot: snapshot)
                    }
                }
            }
        }
    }

    private var lastUpdatedText: String {
        guard let lastSyncDate = appState.lastSyncDate else { return "Waiting for refresh" }
        return "Updated \(lastSyncDate.relativeString)"
    }
}


#endif
