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
    var dashboardWorkspace: some View {
        ZStack(alignment: .bottom) {
            ScrollView {
                VStack(alignment: .center, spacing: 18) {
                    desktopNavigationPill
                    workspaceHeader
                    ModelUsageSummaryCard { navigationPath.append(DashboardRoute.modelUsage) }
                    dashboardCardList(isDesktop: true)
                }
                .frame(maxWidth: 850)
                .padding(.horizontal, 28)
                .padding(.top, 28)
                .padding(.bottom, 112)
                .frame(maxWidth: .infinity, alignment: .top)
            }
            .reorderAutoscroll(reorderAutoscroller)

            bottomControlDock
                .padding(.horizontal, 28)
                .padding(.bottom, 24)
        }
        .background(cinematicWorkspaceBackground)
    }
    var desktopNavigationPill: some View {
        HStack(spacing: 2) {
            navigationPillItem(title: "Dashboard", systemImage: "rectangle.grid.2x2", isActive: true) {}
            navigationPillItem(title: "Activity", systemImage: "waveform.path.ecg", isActive: false) {
                navigationPath.append(DashboardRoute.modelUsage)
            }
            navigationPillItem(title: "Providers", systemImage: "square.stack.3d.up", isActive: false) {
                openSettings()
            }
            navigationPillItem(title: "Settings", systemImage: "gearshape", isActive: false) {
                openSettings()
            }
        }
        .padding(4)
        .background(
            GlassPanel(style: .hud, accent: ProGlassTheme.accent, shape: Capsule(style: .continuous))
        )
    }
    func navigationPillItem(
        title: String,
        systemImage: String,
        isActive: Bool,
        action: @escaping () -> Void
    ) -> some View {
        Button(action: action) {
            Label(title, systemImage: systemImage)
                .font(.system(size: 11, weight: .bold))
                .labelStyle(.titleAndIcon)
                .foregroundStyle(isActive ? .white : .secondary)
                .padding(.horizontal, 10)
                .frame(height: 28)
                .background(
                    Capsule(style: .continuous)
                        .fill(isActive ? ProGlassTheme.accent.opacity(0.18) : Color.clear)
                )
                .overlay(
                    Capsule(style: .continuous)
                        .strokeBorder(isActive ? ProGlassTheme.accent.opacity(0.30) : Color.clear, lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
    }
    var workspaceHeader: some View {
        GlassCardContainer(style: .header, accent: ProGlassTheme.accent, cornerRadius: 20) {
            HStack(alignment: .center, spacing: 16) {
                VStack(alignment: .leading, spacing: 5) {
                    Text("Usage Command Center")
                        .font(.system(size: 20, weight: .bold))
                        .foregroundStyle(.white)

                    Text("Live quota, local telemetry, and provider health in one low-noise glass workspace.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }

                Spacer(minLength: 12)

                HStack(spacing: 8) {
                    HeaderMetricPill(title: "Visible", value: "\(visibleSnapshots.count)", accent: ProGlassTheme.accent)
                    HeaderMetricPill(title: "Sources", value: "\(appState.snapshots.count)", accent: ProGlassTheme.panelAccent)
                }
            }
        }
    }
    var bottomControlDock: some View {
        HStack(spacing: 12) {
            dockButton(systemImage: appState.isSyncing ? "arrow.triangle.2.circlepath" : "arrow.clockwise", title: "Refresh") {
                Task { await appState.refresh(userInitiated: true) }
            }
            .disabled(appState.isSyncing)

            dockButton(systemImage: "gearshape.fill", title: "Settings") {
                openSettings()
            }

            dockButton(systemImage: appState.isHeadlessMode ? "eye.slash.fill" : "eye.fill", title: "Headless") {
                appState.isHeadlessMode.toggle()
            }

            Rectangle()
                .fill(Color.white.opacity(0.10))
                .frame(width: 1, height: 26)

            VStack(alignment: .leading, spacing: 1) {
                Text(lastSyncText)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
                Text(appState.syncErrors.isEmpty ? "All visible sources are monitored locally" : "\(appState.syncErrors.count) source errors")
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(appState.syncErrors.isEmpty ? Color.secondary.opacity(0.62) : Color.red.opacity(0.85))
            }

            Spacer(minLength: 12)

            Text(appState.isSyncing ? "SYNC" : "IDLE")
                .font(.system(size: 10, weight: .bold, design: .monospaced))
                .tracking(1.2)
                .foregroundStyle(appState.isSyncing ? ProGlassTheme.accent : .secondary)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .frame(maxWidth: 720)
        .background(
            GlassPanel(
                style: .hud,
                accent: ProGlassTheme.accent,
                shape: RoundedRectangle(cornerRadius: 18, style: .continuous)
            )
        )
    }
    func dockButton(systemImage: String, title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(title == "Refresh" && appState.isSyncing ? ProGlassTheme.accent : .white.opacity(0.88))
                .frame(width: 32, height: 28)
                .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 9, style: .continuous))
                .overlay(
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .strokeBorder(Color.white.opacity(0.10), lineWidth: 1)
                )
        }
        .buttonStyle(.plain)
        .accessibilityLabel(title)
    }
    var cinematicWorkspaceBackground: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(hex: "#070A12").opacity(0.18),
                    Color(hex: "#0B111D").opacity(0.30),
                    Color.black.opacity(0.20)
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            RadialGradient(
                colors: [
                    ProGlassTheme.accent.opacity(0.10),
                    Color.clear
                ],
                center: UnitPoint(x: 0.58, y: 0.10),
                startRadius: 20,
                endRadius: 520
            )
            .blendMode(.screen)
        }
    }
}
#endif
