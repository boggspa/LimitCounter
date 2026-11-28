import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
#if os(iOS)
import Photos
#endif


// MARK: - DashboardView (extension)

extension DashboardView {
    var emptyDashboardState: some View {
        VStack(alignment: .leading, spacing: 6) {
            if appState.snapshots.isEmpty {
                Text("No synced data yet")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Text("Open the Mac app and refresh it once while both devices are online to publish the first status snapshot.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            } else {
                Text("No providers visible")
                    .font(.subheadline.weight(.semibold))
                    .foregroundStyle(.primary)
                Text("Turn one or more providers back on in Settings to show their cards here.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.vertical, 6)
    }
    var sharedControlPill: some View {
        HStack(spacing: 0) {
            controlPillButton(
                accessibilityLabel: appState.isSyncing ? "Refreshing dashboard" : "Refresh dashboard"
            ) {
                Task { await appState.refresh(userInitiated: true) }
            } label: {
                Image(systemName: "arrow.clockwise")
                    .foregroundStyle(.white)
            }
            .disabled(appState.isSyncing)

            Rectangle()
                .fill(Color.white.opacity(0.12))
                .frame(width: 1, height: 18)
                .padding(.vertical, 6)

            controlPillButton(
                accessibilityLabel: "Model usage"
            ) {
                navigationPath.append(DashboardRoute.modelUsage)
            } label: {
                Image(systemName: "chart.xyaxis.line")
                    .foregroundStyle(.white)
            }

            Rectangle()
                .fill(Color.white.opacity(0.12))
                .frame(width: 1, height: 18)
                .padding(.vertical, 6)

            controlPillButton(
                accessibilityLabel: "Open settings"
            ) {
                openSettings()
            } label: {
                Image(systemName: "gearshape.fill")
                    .foregroundStyle(.white)
            }

            Rectangle()
                .fill(Color.white.opacity(0.12))
                .frame(width: 1, height: 18)
                .padding(.vertical, 6)

            compactLayoutMenu

            #if os(iOS)
            Rectangle()
                .fill(Color.white.opacity(0.12))
                .frame(width: 1, height: 18)
                .padding(.vertical, 6)

            controlPillButton(
                accessibilityLabel: "Take screenshot of quota card"
            ) {
                takeQuotaCardScreenshot()
            } label: {
                Image(systemName: "camera.fill")
                    .foregroundStyle(.white)
            }
            #endif

            #if os(macOS)
            Rectangle()
                .fill(Color.white.opacity(0.12))
                .frame(width: 1, height: 18)
                .padding(.vertical, 6)

            controlPillButton(
                accessibilityLabel: appState.isHeadlessMode ? "Disable Headless Mode" : "Enable Headless Mode"
            ) {
                appState.isHeadlessMode.toggle()
            } label: {
                Image(systemName: appState.isHeadlessMode ? "eye.slash.fill" : "eye.fill")
                    .foregroundStyle(appState.isHeadlessMode ? ProGlassTheme.accent : .white)
            }
            #endif
        }
        .padding(4)
        .background(
            GlassPanel(style: .hud, accent: ProGlassTheme.accent, shape: Capsule(style: .continuous))
        )
    }
    /// The compact-layout control: a three-way picker between compact
    /// off, the provider-grouped ("Standard") compact card, and the
    /// period-grouped ("Period") one. Rendered as a menu rather than a
    /// toggle so all three styles are one click away.
    var compactLayoutMenu: some View {
        Menu {
            // Plain buttons rather than a `Picker`: a button action only
            // ever runs on a real click, so the stored layout can't be
            // rewritten as a side effect of the menu being built.
            Section("Compact layout") {
                ForEach(DashboardLayoutMode.allCases, id: \.self) { mode in
                    Button {
                        layoutModeStore.setMode(mode)
                    } label: {
                        Label(
                            mode.pickerTitle,
                            systemImage: layoutModeStore.mode == mode ? "checkmark" : mode.pickerIconName
                        )
                    }
                }
            }
        } label: {
            // SF symbols: `rectangle.compress.vertical` while compact is
            // off (the action would compress), `rectangle.expand.vertical`
            // in the provider-grouped style (the action would expand), and
            // a clock for the period-grouped style.
            Image(systemName: compactLayoutIconName)
                .font(.system(size: 13, weight: .semibold))
                .foregroundStyle(layoutModeStore.mode.isCompact ? ProGlassTheme.accent : .white)
                .frame(width: 34, height: 30)
                .contentShape(Rectangle())
        }
        .menuStyle(.borderlessButton)
        .menuIndicator(.hidden)
        .fixedSize()
        .accessibilityLabel("Compact layout: \(layoutModeStore.mode.pickerTitle)")
    }
    var compactLayoutIconName: String {
        switch layoutModeStore.mode {
        case .standard: return "rectangle.compress.vertical"
        case .compact: return "rectangle.expand.vertical"
        case .compactPeriod: return "clock.arrow.circlepath"
        }
    }
    func controlPillButton<Label: View>(
        accessibilityLabel: String,
        action: @escaping () -> Void,
        @ViewBuilder label: () -> Label
    ) -> some View {
        Button(action: action) {
            label()
                .font(.system(size: 13, weight: .semibold))
                .frame(width: 34, height: 30)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityLabel(accessibilityLabel)
    }
}
