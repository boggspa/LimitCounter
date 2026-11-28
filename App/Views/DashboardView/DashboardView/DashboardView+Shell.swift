import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
#if os(iOS)
import Photos
#endif

// MARK: - DashboardView
// MARK: - DashboardView
extension DashboardView {

    @ViewBuilder
    var usageAlertToastHost: some View {
        if let alert = appState.usageAlerts.first {
            UsageAlertToastView(
                alert: alert,
                pendingCount: appState.usageAlerts.count,
                onOpen: {
                    appState.openUsageAlert(alert)
                },
                onDismiss: {
                    appState.dismissUsageAlert(alert)
                }
            )
            .padding(.horizontal, 12)
            .padding(.top, 12)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topTrailing)
            .transition(.move(edge: .top).combined(with: .opacity))
            .zIndex(10)
            .animation(.spring(response: 0.28, dampingFraction: 0.86), value: appState.usageAlerts)
        }
    }
    var dashboardTopBar: some View {
        HStack(spacing: 0) {
            #if os(macOS)
            // Keep the traffic lights clear and let only the unused portion
            // of this bar move the window; the control pill stays clickable.
            Color.clear.frame(width: 110, height: 32)
                .allowsHitTesting(false)
            Color.clear
                .frame(maxWidth: .infinity)
                .frame(height: 32)
                .contentShape(Rectangle())
                .gesture(WindowDragGesture())
            #else
            Spacer(minLength: 0)
            #endif
            sharedControlPill
        }
    }

    @ViewBuilder
    var dashboardSurface: some View {
        #if os(macOS)
        GeometryReader { proxy in
            if proxy.size.width >= 720 && proxy.size.height >= 500 {
                desktopDashboardShell
                    .frame(width: proxy.size.width, height: proxy.size.height, alignment: .top)
                    .overlay(alignment: .top) {
                        HStack(spacing: 0) {
                            Color.clear.frame(width: 110, height: 24)
                                .allowsHitTesting(false)
                            Color.clear
                                .frame(height: 24)
                                .contentShape(Rectangle())
                                .gesture(WindowDragGesture())
                        }
                    }
            } else {
                compactDashboardShell
            }
        }
        #else
        GeometryReader { proxy in
            if layoutModeStore.mode.isCompact {
                compactDashboardShell
            } else if shouldUseIPadDashboard(size: proxy.size) {
                iPadDashboardShell(size: proxy.size)
            } else {
                compactDashboardShell
            }
        }
        #endif
    }
    var compactDashboardShell: some View {
        VStack(spacing: 0) {
            dashboardTopBar
                .padding(.horizontal, 12)
                .padding(.top, 8)
                .padding(.bottom, 4)

            ScrollView {
                dashboardCardList(isDesktop: false)
                    .padding(.horizontal, 10)
                    .padding(.vertical, 8)
            }
            .reorderAutoscroll(reorderAutoscroller)
        }
    }

    #if os(macOS)
    var desktopDashboardShell: some View {
        HStack(alignment: .top, spacing: 0) {
            dashboardSidebar
                .frame(width: 252)

            Rectangle()
                .fill(Color.white.opacity(0.07))
                .frame(width: 1)
                .blendMode(.screen)

            dashboardWorkspace
                .frame(maxHeight: .infinity, alignment: .top)
        }
    }

    #endif

    #if os(iOS)
    #endif
}
