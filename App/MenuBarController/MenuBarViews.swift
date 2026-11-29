import SwiftUI
import AppKit

#if os(macOS)

// MARK: - MenuBarPopoverView

struct MenuBarPopoverView: View {
    @Environment(\.openWindow) var openWindow
    @ObservedObject var appState: AppStateStore
    @StateObject var panelStore = PinnedPanelStore.shared
    @State var selectedProviderID: ProviderID?

    var visibleSnapshots: [QuotaSnapshot] {
        appState.visibleSnapshots
            .filter { $0.providerID.isUserFacingInProviderLists && $0.hasContent }
            .sorted {
                ProviderCardOrderStore.nonisolatedRank(for: $0.providerID) < ProviderCardOrderStore.nonisolatedRank(for: $1.providerID)
            }
    }

    /// One chip per provider, however many accounts it has.
    var visibleProviderIDs: [ProviderID] {
        var seen = Set<ProviderID>()
        return visibleSnapshots.compactMap { seen.insert($0.providerID).inserted ? $0.providerID : nil }
    }

    /// Every account of the selected provider, primary first.
    var selectedSnapshots: [QuotaSnapshot] {
        let providerID = selectedProviderID.flatMap { visibleProviderIDs.contains($0) ? $0 : nil }
            ?? visibleProviderIDs.first
        guard let providerID else { return [] }
        return visibleSnapshots.filter { $0.providerID == providerID }
    }

    var selectedSnapshot: QuotaSnapshot? {
        selectedSnapshots.first
    }

    var body: some View {
        ZStack {
            LiquidGlassBackdrop(style: .liquidGlass, intensity: .popover)

            VStack(spacing: 12) {
                header
                providerSwitcher

                ScrollView {
                    VStack(spacing: 12) {
                        overviewSection
                        ModelUsageSummaryCard {
                            appState.pendingModelUsageNavigation = true
                            openWindow(id: "dashboard")
                            NSApplication.shared.activate(ignoringOtherApps: true)
                        }

                        if selectedSnapshots.isEmpty {
                            emptyState
                        } else {
                            ForEach(selectedSnapshots) { snapshot in
                                focusedProviderSection(snapshot)
                            }
                        }
                    }
                    .padding(.horizontal, 12)
                    .padding(.bottom, 12)
                }

                footerActions
            }
            .padding(.top, 12)
        }
        .preferredColorScheme(.dark)
        .onAppear {
            selectedProviderID = selectedSnapshot?.providerID
            FloatingPanelManager.shared.reconcile()
        }
    }







}


// MARK: - MenuBarOverviewRow



// MARK: - MiniMetadataLine



// MARK: - FloatingOverviewPanelView


#endif
