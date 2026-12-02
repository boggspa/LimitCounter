import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
#if os(iOS)
import Photos
#endif


#if os(macOS)
// MARK: - DashboardView (extension)

extension DashboardView {
    var dashboardSidebar: some View {
        VStack(alignment: .leading, spacing: 14) {
            sidebarBrandLockup
                .padding(.top, 42)

            sidebarSectionTitle("Control")

            VStack(spacing: 6) {
                SidebarUtilityRow(
                    title: "Dashboard",
                    subtitle: "\(visibleSnapshots.count) visible providers",
                    systemImage: "gauge",
                    accent: ProGlassTheme.accent,
                    isActive: true
                )

                SidebarUtilityRow(
                    title: appState.isSyncing ? "Refreshing" : "Refresh",
                    subtitle: lastSyncText,
                    systemImage: appState.isSyncing ? "arrow.triangle.2.circlepath" : "arrow.clockwise",
                    accent: ProGlassTheme.accent,
                    isActive: appState.isSyncing
                ) {
                    Task { await appState.refresh(userInitiated: true) }
                }
            }

            sidebarSectionTitle("Providers")

            ScrollView {
                VStack(spacing: 5) {
                    ForEach(ProviderID.userFacingCases) { providerID in
                        if let route = routeForProvider(providerID) {
                            NavigationLink(value: route) {
                                ProviderSidebarRow(
                                    providerID: providerID,
                                    snapshot: snapshotFor(providerID),
                                    isVisible: visibilityStore.isVisible(providerID)
                                )
                            }
                            .buttonStyle(.plain)
                        } else {
                            ProviderSidebarRow(
                                providerID: providerID,
                                snapshot: snapshotFor(providerID),
                                isVisible: visibilityStore.isVisible(providerID)
                            )
                            .opacity(0.72)
                        }
                    }
                }
            }

            Spacer(minLength: 10)

            sidebarStatusPanel
        }
        .padding(.horizontal, 14)
        .padding(.bottom, 14)
        .frame(maxHeight: .infinity, alignment: .top)
        .background(
            GlassPanel(
                style: .darkPanel,
                accent: ProGlassTheme.accent,
                shape: Rectangle()
            )
        )
    }
    var sidebarBrandLockup: some View {
        HStack(alignment: .center, spacing: 10) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(ProGlassTheme.accent.opacity(0.14))
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .strokeBorder(ProGlassTheme.accent.opacity(0.24), lineWidth: 1)
                Image(systemName: "chart.bar.xaxis")
                    .font(.system(size: 17, weight: .bold))
                    .foregroundStyle(ProGlassTheme.accent)
            }
            .frame(width: 34, height: 34)

            VStack(alignment: .leading, spacing: 1) {
                Text("Limit Counter")
                    .font(.system(size: 14, weight: .bold))
                    .foregroundStyle(.white)
                Text("Quota monitor")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }
        }
    }
    func sidebarSectionTitle(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.system(size: 9, weight: .bold))
            .tracking(0.9)
            .foregroundStyle(.tertiary)
            .padding(.top, 2)
    }
    var sidebarStatusPanel: some View {
        GlassCardContainer(style: .hud, accent: ProGlassTheme.accent, cornerRadius: 14) {
            VStack(alignment: .leading, spacing: 9) {
                Text("Sync Monitor")
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white.opacity(0.88))

                StatusReadoutRow(title: "State", value: appState.isSyncing ? "Active" : "Idle", color: appState.isSyncing ? ProGlassTheme.accent : .secondary)
                StatusReadoutRow(title: "Errors", value: "\(appState.syncErrors.count)", color: appState.syncErrors.isEmpty ? .secondary : .red)
                StatusReadoutRow(title: "Interval", value: "\(dashboardRefreshIntervalSeconds)s", color: .secondary)

                Button {
                    openSettings()
                } label: {
                    Label("Open Settings", systemImage: "slider.horizontal.3")
                        .font(.caption.weight(.semibold))
                        .frame(maxWidth: .infinity)
                        .padding(.vertical, 7)
                        .foregroundStyle(.white)
                        .background(ProGlassTheme.accent.opacity(0.20), in: Capsule(style: .continuous))
                }
                .buttonStyle(.plain)
                .padding(.top, 2)
            }
        }
    }
}
#endif
