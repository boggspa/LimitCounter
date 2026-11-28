import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
#if os(iOS)
import Photos
#endif

// MARK: - DashboardView
// MARK: - DashboardView
struct DashboardView: View {
    @EnvironmentObject private var appState: AppStateStore
    @StateObject private var visibilityStore = ProviderVisibilityStore.shared
    @StateObject private var orderStore = ProviderCardOrderStore.shared
    @StateObject private var layoutModeStore = DashboardLayoutModeStore.shared
    /// Drags of whole cards; each compact block and period section runs its own.
    @StateObject private var cardReorder = ReorderController()
    @StateObject private var reorderAutoscroller = ReorderAutoscroller()
    @State private var showSettings = false
    #if os(macOS)
    @ObservedObject private var setupPresenter = ProviderSetupPresenter.shared
    #endif
    @State private var navigationPath = NavigationPath()
    @AppStorage("dashboardRefreshIntervalSeconds") private var dashboardRefreshIntervalSeconds: Int = 60
    #if os(iOS)
    @State private var screenshotSaveAlert: ScreenshotSaveAlert?
    #endif

    var body: some View {
        NavigationStack(path: $navigationPath) {
            ZStack {
                LiquidGlassBackdrop()

#if os(macOS)
                TransparentWindowConfigurator(cornerRadius: 18)
                    .frame(width: 0, height: 0)
#endif

                dashboardSurface

                usageAlertToastHost
            }
            .refreshable {
                await appState.refresh(userInitiated: true)
            }
            .task(id: dashboardRefreshIntervalSeconds) {
                await appState.refresh()
                while !Task.isCancelled {
                    let delay = appState.suggestedRefreshDelay(defaultIntervalSeconds: dashboardRefreshIntervalSeconds)
                    try? await Task.sleep(for: .seconds(delay))
                    if Task.isCancelled { break }
                    await appState.refresh()
                }
            }
            .navigationTitle("")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .navigationDestination(for: DashboardRoute.self) { route in
                switch route {
                case .modelUsage:
                    ModelUsageDashboardView()
                case .provider(let snapshot):
                    ProviderDetailView(snapshot: snapshot)
                case .codexCombined(let usageSnapshot, let telemetrySnapshot):
                    CodexDetailView(usageSnapshot: usageSnapshot, telemetrySnapshot: telemetrySnapshot)
                }
            }
        }
        .tint(ProGlassTheme.accent)
        .sheet(isPresented: $showSettings) {
            SettingsView()
        }
        #if os(iOS)
        .alert(
            screenshotSaveAlert?.title ?? "Screenshot",
            isPresented: Binding(
                get: { screenshotSaveAlert != nil },
                set: { isPresented in
                    if !isPresented {
                        screenshotSaveAlert = nil
                    }
                }
            )
        ) {
            if screenshotSaveAlert?.offersSettings == true {
                Button("Open Settings") {
                    openAppSettings()
                }
            }
            Button("OK", role: .cancel) {
                screenshotSaveAlert = nil
            }
        } message: {
            Text(screenshotSaveAlert?.message ?? "")
        }
        #endif
        .onChange(of: appState.pendingDeepLinkProviderID) { newValue in
            guard let providerID = newValue else { return }
            if let route = routeForProvider(providerID) {
                navigationPath = NavigationPath()
                navigationPath.append(route)
            }
            appState.pendingDeepLinkProviderID = nil
        }
        .onChange(of: appState.pendingDeepLinkAccountKey) { _ in openPendingAccountRoute() }
        .onChange(of: appState.snapshots) { _ in openPendingAccountRoute() }
        .onChange(of: appState.pendingModelUsageNavigation) { pending in
            if pending { openModelUsage() }
        }
        .onAppear {
            #if os(macOS)
            setupPresenter.configure(appState: appState)
            #endif
            openPendingAccountRoute()
            if appState.pendingModelUsageNavigation { openModelUsage() }
        }
    }

    private func openModelUsage() {
        navigationPath = NavigationPath()
        navigationPath.append(DashboardRoute.modelUsage)
        appState.pendingModelUsageNavigation = false
    }

    @ViewBuilder
    private var usageAlertToastHost: some View {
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

    private func openSettings() {
        #if os(macOS)
        // One surface on macOS: providers and preferences are both pages in the
        // setup window, which the presenter owns and sizes.
        setupPresenter.configure(appState: appState)
        setupPresenter.present()
        #else
        showSettings = true
        #endif
    }

    private var dashboardTopBar: some View {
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
    private var dashboardSurface: some View {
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

    private var compactDashboardShell: some View {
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
    private var desktopDashboardShell: some View {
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

    private var dashboardSidebar: some View {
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

    private var sidebarBrandLockup: some View {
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

    private func sidebarSectionTitle(_ title: String) -> some View {
        Text(title.uppercased())
            .font(.system(size: 9, weight: .bold))
            .tracking(0.9)
            .foregroundStyle(.tertiary)
            .padding(.top, 2)
    }

    private var sidebarStatusPanel: some View {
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

    private var dashboardWorkspace: some View {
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

    private var desktopNavigationPill: some View {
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

    private func navigationPillItem(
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

    private var workspaceHeader: some View {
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

    private var bottomControlDock: some View {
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

    private func dockButton(systemImage: String, title: String, action: @escaping () -> Void) -> some View {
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

    private var cinematicWorkspaceBackground: some View {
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
    #endif

    #if os(iOS)
    private func shouldUseIPadDashboard(size: CGSize) -> Bool {
        UIDevice.current.userInterfaceIdiom == .pad && size.width >= 860 && size.height >= 560
    }

    private func iPadDashboardShell(size: CGSize) -> some View {
        let rightColumnWidth = min(max(size.width * 0.34, 360), 470)

        return VStack(spacing: 0) {
            iPadDashboardHeader
                .padding(.horizontal, 16)
                .padding(.top, 12)
                .padding(.bottom, 10)

            HStack(alignment: .top, spacing: 14) {
                iPadUsageColumn
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                iPadInsightColumn
                    .frame(width: rightColumnWidth)
                    .frame(maxHeight: .infinity)
            }
            .padding(.horizontal, 14)
            .padding(.bottom, 14)
        }
        .background(iPadWorkspaceBackground)
    }

    private var iPadDashboardHeader: some View {
        HStack(alignment: .center, spacing: 12) {
            VStack(alignment: .leading, spacing: 3) {
                Text("Dashboard")
                    .font(.system(size: 20, weight: .bold))
                    .foregroundStyle(.white)

                Text(lastSyncText)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 16)

            iPadStatusTiles

            sharedControlPill
        }
    }

    private var iPadStatusTiles: some View {
        HStack(spacing: 8) {
            iPadStatusTile(title: "Meters", value: "\(usageMeterCards.count)", accent: ProGlassTheme.accent)
            iPadStatusTile(title: "Signals", value: "\(appState.syncErrors.count)", accent: appState.syncErrors.isEmpty ? ProGlassTheme.panelAccent : .red)
        }
    }

    private func iPadStatusTile(title: String, value: String, accent: Color) -> some View {
        VStack(alignment: .trailing, spacing: 1) {
            Text(title.uppercased())
                .font(.system(size: 8, weight: .bold))
                .tracking(0.7)
                .foregroundStyle(.tertiary)
            Text(value)
                .font(.system(size: 16, weight: .bold, design: .monospaced))
                .foregroundStyle(accent)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 6)
        .background(accent.opacity(0.09), in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(accent.opacity(0.18), lineWidth: 1)
        )
    }

    private var iPadUsageColumn: some View {
        GlassCardContainer(style: .bare, accent: ProGlassTheme.accent, cornerRadius: 22) {
            VStack(alignment: .leading, spacing: 10) {
                iPadColumnHeader(
                    title: "Meters",
                    subtitle: "\(usageMeterCards.count) active cards",
                    systemImage: "gauge.with.dots.needle.50percent",
                    accent: ProGlassTheme.accent
                )
                .padding(.horizontal, 2)

                ScrollView {
                    LazyVStack(spacing: 12) {
                        if usageMeterCards.isEmpty {
                            GlassCardContainer(style: .panel, accent: ProGlassTheme.accent, cornerRadius: 16) {
                                emptyDashboardState
                            }
                        } else {
                            ForEach(usageMeterCards) { item in
                                dashboardCard(item)
                            }
                        }
                    }
                    .reorderStack(
                        controller: cardReorder,
                        order: usageMeterCards.map(\.id),
                        accent: cardAccent,
                        onMove: { key, gap in moveCard(key, toGap: gap, among: usageMeterCards) },
                        phantom: cardPhantom
                    )
                    .padding(.bottom, 8)
                }
                .reorderAutoscroll(reorderAutoscroller)
            }
        }
    }

    private var iPadInsightColumn: some View {
        VStack(alignment: .leading, spacing: 10) {
            iPadColumnHeader(
                title: "Telemetry",
                subtitle: "\(iPadInsightSnapshots.count) sources",
                systemImage: "waveform.path.ecg.rectangle",
                accent: ProGlassTheme.panelAccent
            )

            ScrollView {
                VStack(spacing: 12) {
                    ModelUsageSummaryCard { navigationPath.append(DashboardRoute.modelUsage) }
                    LLMActivityHeatmapView(snapshots: appState.snapshots, modelUsage: appState.modelUsage)
                        .frame(height: 232)

                    ForEach(iPadInsightSnapshots) { snapshot in
                        iPadInsightCard(snapshot)
                    }

                    if iPadInsightSnapshots.isEmpty {
                        GlassCardContainer(style: .panel, accent: ProGlassTheme.panelAccent, cornerRadius: 16) {
                            Text("No telemetry yet")
                                .font(.caption.weight(.semibold))
                                .foregroundStyle(.secondary)
                                .frame(maxWidth: .infinity, alignment: .leading)
                        }
                    }
                }
                .padding(.bottom, 8)
            }
        }
    }

    private func iPadColumnHeader(title: String, subtitle: String, systemImage: String, accent: Color) -> some View {
        HStack(spacing: 9) {
            Image(systemName: systemImage)
                .font(.system(size: 13, weight: .bold))
                .foregroundStyle(accent)
                .frame(width: 28, height: 28)
                .background(accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 9, style: .continuous))

            VStack(alignment: .leading, spacing: 1) {
                Text(title)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(.white.opacity(0.92))
                Text(subtitle)
                    .font(.caption2.weight(.semibold))
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 8)
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            GlassPanel(
                style: .hud,
                accent: accent,
                shape: RoundedRectangle(cornerRadius: 16, style: .continuous)
            )
        )
    }

    private func iPadInsightCard(_ snapshot: QuotaSnapshot) -> some View {
        let accent = iPadAccent(for: snapshot)
        let metricItems = iPadMetricItems(for: snapshot)
        let balanceItems = iPadBalanceItems(for: snapshot)

        return GlassCardContainer(style: .panel, accent: accent, cornerRadius: 16) {
            VStack(alignment: .leading, spacing: 9) {
                HStack(spacing: 8) {
                    ProviderBrandIconView(providerID: iPadDisplayProvider(for: snapshot), size: 22)

                    VStack(alignment: .leading, spacing: 1) {
                        Text(iPadInsightTitle(for: snapshot))
                            .font(.caption.weight(.bold))
                            .foregroundStyle(.white.opacity(0.92))
                            .lineLimit(1)

                        Text(snapshot.statsSectionTitle ?? snapshot.balancesSectionTitle ?? "Local telemetry")
                            .font(.caption2.weight(.semibold))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                    }

                    Spacer(minLength: 8)

                    Text(snapshot.fetchedAt.relativeString)
                        .font(.system(size: 9, weight: .bold))
                        .foregroundStyle(.tertiary)
                        .lineLimit(1)
                }

                if !snapshot.signals.isEmpty {
                    VStack(spacing: 6) {
                        ForEach(snapshot.signals.prefix(2)) { signal in
                            iPadSignalRow(signal, accent: accent)
                        }
                    }
                }

                if !metricItems.isEmpty {
                    SnapshotMetricListView(items: Array(metricItems.prefix(6)), accentColor: accent)
                }

                if !balanceItems.isEmpty {
                    SnapshotMetricListView(items: Array(balanceItems.prefix(3)), accentColor: accent)
                }
            }
        }
    }

    private func iPadSignalRow(_ signal: QuotaSignal, accent: Color) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: "sparkles.rectangle.stack")
                .font(.system(size: 11, weight: .bold))
                .foregroundStyle(accent)
                .frame(width: 20, height: 20)
                .background(accent.opacity(0.12), in: RoundedRectangle(cornerRadius: 6, style: .continuous))

            VStack(alignment: .leading, spacing: 2) {
                Text(signal.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(signal.message)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
        }
        .padding(8)
        .background(Color.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
    }

    private var usageMeterCards: [DashboardCardItem] {
        dashboardCards.filter { item in
            if case .heatmap = item { return false }
            return true
        }
    }

    private var iPadInsightSnapshots: [QuotaSnapshot] {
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

    private func iPadInsightRank(for providerID: ProviderID) -> Int {
        if providerID == .codexTelemetry { return ProviderCardOrderStore.nonisolatedRank(for: .openai) - 1 }
        return ProviderCardOrderStore.nonisolatedRank(for: providerID)
    }

    private func iPadDisplayProvider(for snapshot: QuotaSnapshot) -> ProviderID {
        snapshot.providerID == .codexTelemetry ? .openai : snapshot.providerID
    }

    private func iPadAccent(for snapshot: QuotaSnapshot) -> Color {
        Color(hex: iPadDisplayProvider(for: snapshot).accentColorHex)
    }

    private func iPadInsightTitle(for snapshot: QuotaSnapshot) -> String {
        snapshot.providerID == .codexTelemetry ? "Codex Telemetry" : snapshot.displayName
    }

    private func iPadMetricItems(for snapshot: QuotaSnapshot) -> [SnapshotMetricItem] {
        snapshot.stats.map {
            SnapshotMetricItem(id: $0.id, title: $0.label, value: $0.valueText, subtitle: $0.subtitle)
        }
    }

    private func iPadBalanceItems(for snapshot: QuotaSnapshot) -> [SnapshotMetricItem] {
        snapshot.balances.map {
            SnapshotMetricItem(
                id: $0.id,
                title: $0.label,
                value: $0.valueText,
                subtitle: $0.subtitle ?? $0.resetDate.map { "Resets \($0.countdownString)" }
            )
        }
    }

    private var iPadWorkspaceBackground: some View {
        ZStack {
            LinearGradient(
                colors: [
                    Color(hex: "#070A12").opacity(0.20),
                    Color(hex: "#0B111D").opacity(0.30),
                    Color.black.opacity(0.20)
                ],
                startPoint: .top,
                endPoint: .bottom
            )

            RadialGradient(
                colors: [
                    ProGlassTheme.accent.opacity(0.05),
                    Color.clear
                ],
                center: UnitPoint(x: 0.58, y: 0.10),
                startRadius: 20,
                endRadius: 620
            )
            .blendMode(.screen)
        }
    }
    #endif

    private var visibleSnapshots: [QuotaSnapshot] {
        appState.visibleSnapshots.filter { visibilityStore.isVisible($0.providerID) }
    }

    /// One card per account. Codex's local telemetry belongs to its primary
    /// account, so only that card combines the two; any other Codex account
    /// gets a card of its own rather than being dropped.
    private var dashboardCards: [DashboardCardItem] {
        let snapshots = visibleSnapshots
        let allSnapshots = appState.snapshots

        var cards: [DashboardCardItem] = []

        if visibilityStore.isVisible(.heatmap) {
            cards.append(.heatmap(snapshots: appState.snapshots, modelUsage: appState.modelUsage))
        }

        let usageSnapshot = snapshots.first { $0.providerID == .openai && $0.isPrimaryAccount }
        let telemetrySnapshot = allSnapshots.first {
            $0.providerID == .codexTelemetry && $0.fetchState == .success && $0.hasContent
        }
        var combinedAccount: ProviderAccountKey?
        if let usageSnapshot, let telemetrySnapshot {
            cards.append(.combinedCodex(usageSnapshot: usageSnapshot, telemetrySnapshot: telemetrySnapshot))
            combinedAccount = usageSnapshot.accountKey
        }

        for snapshot in snapshots
        where snapshot.providerID != .codexTelemetry && snapshot.accountKey != combinedAccount {
            cards.append(.snapshot(snapshot))
        }

        let cardsByKey = Dictionary(cards.map { ($0.orderKey, $0) }, uniquingKeysWith: { first, _ in first })
        return orderStore.sortedCards(Array(cardsByKey.keys)).compactMap { cardsByKey[$0] }
    }

    private func snapshotFor(_ providerID: ProviderID) -> QuotaSnapshot? {
        appState.snapshots.first { $0.providerID == providerID }
    }

    private func routeForProvider(_ providerID: ProviderID) -> DashboardRoute? {
        routeForAccount(.primary(providerID))
    }

    private func routeForAccount(_ account: ProviderAccountKey) -> DashboardRoute? {
        guard let snapshot = appState.snapshots.first(where: { $0.accountKey == account }) else { return nil }

        if account == .primary(.openai),
           let telemetrySnapshot = appState.snapshots.first(where: { $0.providerID == .codexTelemetry && $0.fetchState == .success && $0.hasContent }) {
            return .codexCombined(usageSnapshot: snapshot, telemetrySnapshot: telemetrySnapshot)
        }

        return .provider(snapshot)
    }

    private func openPendingAccountRoute() {
        guard let account = appState.pendingDeepLinkAccountKey,
              let route = routeForAccount(account) else { return }
        navigationPath = NavigationPath()
        navigationPath.append(route)
        appState.pendingDeepLinkAccountKey = nil
    }

    private var lastSyncText: String {
        if appState.isSyncing {
            return "Refreshing now"
        }
        if let lastSyncDate = appState.lastSyncDate {
            return "Updated \(lastSyncDate.relativeString)"
        }
        return "Awaiting first refresh"
    }

    @ViewBuilder
    private func dashboardCardList(isDesktop: Bool) -> some View {
        // Wrapping the card stack in `GlassEffectContainer` lets the
        // OS render all of the per-card Liquid Glass surfaces in a
        // single shared pass — they share specular lighting, edge
        // lensing, and can morph together during scroll. The default
        // spacing parameter controls how closely-stacked glass blobs
        // start visually merging; the dashboard's 10-12pt gap is wide
        // enough that we don't need a tighter value.
        if #available(macOS 26.0, iOS 26.0, *) {
            GlassEffectContainer {
                dashboardCardLazyStack(isDesktop: isDesktop)
            }
        } else {
            dashboardCardLazyStack(isDesktop: isDesktop)
        }
    }

    private func dashboardCardLazyStack(isDesktop: Bool) -> some View {
        let cards = dashboardCards
        let isCompact = layoutModeStore.mode.isCompact
        return LazyVStack(spacing: isDesktop ? 12 : 10) {
            if isCompact {
                compactLayoutBody(isDesktop: isDesktop)
            } else if cards.isEmpty {
                GlassCardContainer(style: .panel, accent: ProGlassTheme.accent, cornerRadius: 16) {
                    emptyDashboardState
                }
            } else {
                ForEach(cards) { item in
                    dashboardCard(item)
                }
            }
        }
        .reorderStack(
            controller: cardReorder,
            order: isCompact ? compactStackOrder : cards.map(\.id),
            accent: cardAccent,
            onMove: { key, gap in
                if layoutModeStore.mode.isCompact {
                    moveCompactStackItem(key, toGap: gap)
                } else {
                    moveCard(key, toGap: gap, among: dashboardCards)
                }
            },
            phantom: cardPhantom
        )
        .frame(maxWidth: isDesktop ? 760 : .infinity, alignment: .topLeading)
    }

    /// Compact layout: a single tall card lists every visible
    /// provider's meters back-to-back, with the activity heatmap kept
    /// as its own card below. The provider order matches the standard
    /// layout's `dashboardCards` (so user reordering carries over).
    @ViewBuilder
    private func compactLayoutBody(isDesktop: Bool) -> some View {
        let snapshots = orderedCompactSnapshots()
        if !isDesktop {
            ModelUsageSummaryCard { navigationPath.append(DashboardRoute.modelUsage) }
        }
        if snapshots.isEmpty {
            GlassCardContainer(style: .panel, accent: ProGlassTheme.accent, cornerRadius: 16) {
                emptyDashboardState
            }
        } else {
            let showsHeatmap = visibilityStore.isVisible(.heatmap)
            let heatmapLeads = showsHeatmap && heatmapSortsAboveCompactStack(snapshots)

            if heatmapLeads {
                compactHeatmapCard
            }

            Group {
                if layoutModeStore.mode == .compactPeriod {
                    PeriodCompactDashboardCardView(snapshots: snapshots)
                } else {
                    CompactDashboardCardView(snapshots: snapshots, orderStore: orderStore)
                }
            }
            .reorderItem(Self.compactMetersKey, controller: cardReorder)

            if showsHeatmap && !heatmapLeads {
                compactHeatmapCard
            }
        }
    }

    private var compactHeatmapCard: some View {
        let key = ProviderAccountKey.primary(.heatmap).rawValue
        return LLMActivityHeatmapView(snapshots: appState.snapshots, modelUsage: appState.modelUsage)
            .overlay(alignment: .top) { cardGrip(key: key, label: "Activity") }
            .reorderItem(key, controller: cardReorder)
    }

    /// Compact mode folds every provider into a single card, so the
    /// heatmap can only sit above or below that stack. It leads when the
    /// user has dragged it above the first visible provider in the
    /// standard layout.
    private func heatmapSortsAboveCompactStack(_ snapshots: [QuotaSnapshot]) -> Bool {
        guard let first = snapshots.first else { return false }
        return orderStore.sortedCards([first.accountKey, .primary(.heatmap)]).first == .primary(.heatmap)
    }

    /// The meters card in the compact layouts' card stack; it is not dragged
    /// itself, but the heatmap can be dropped above or below it.
    private static let compactMetersKey = "compact-meters"

    private var compactStackOrder: [String] {
        let snapshots = orderedCompactSnapshots()
        guard visibilityStore.isVisible(.heatmap), !snapshots.isEmpty else { return [Self.compactMetersKey] }
        let heatmap = ProviderAccountKey.primary(.heatmap).rawValue
        return heatmapSortsAboveCompactStack(snapshots)
            ? [heatmap, Self.compactMetersKey]
            : [Self.compactMetersKey, heatmap]
    }

    /// In the compact layouts only the heatmap moves, to above the meters
    /// (gap 0) or below them.
    private func moveCompactStackItem(_ key: String, toGap gap: Int) {
        guard key == ProviderAccountKey.primary(.heatmap).rawValue else { return }
        let providers = orderedCompactSnapshots().map(\.accountKey)
        orderStore.move(
            .primary(.heatmap),
            toGap: gap == 0 ? 0 : providers.count,
            among: [.primary(.heatmap)] + providers
        )
    }

    private func moveCard(_ key: String, toGap gap: Int, among cards: [DashboardCardItem]) {
        guard let card = ProviderAccountKey(rawValue: key) else { return }
        orderStore.move(card, toGap: gap, among: cards.map(\.orderKey))
    }

    private func cardAccent(_ key: String) -> Color {
        ProviderAccountKey(rawValue: key).map { Color(hex: $0.providerID.accentColorHex) } ?? ProGlassTheme.accent
    }

    @ViewBuilder
    private func cardPhantom(_ key: String) -> some View {
        if let card = ProviderAccountKey(rawValue: key) {
            ReorderPhantomChip(
                providerID: card.providerID,
                title: dashboardCards.first { $0.orderKey == card }?.title
                    ?? (card.providerID == .heatmap ? "Activity" : card.providerID.displayName)
            )
        }
    }

    private func cardGrip(key: String, label: String) -> some View {
        ReorderGrip(key: key, label: label, style: .bar, controller: cardReorder)
            .padding(.top, 1)
    }

    /// Returns visible snapshots in the same order the standard layout
    /// produces — respecting `ProviderCardOrderStore` ranks and the
    /// alphabetical tiebreaker.
    private func orderedCompactSnapshots() -> [QuotaSnapshot] {
        let snapshots = visibleSnapshots.filter { $0.providerID != .codexTelemetry }
        let snapshotsByKey = Dictionary(
            snapshots.map { ($0.accountKey, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        return orderStore.sortedCards(Array(snapshotsByKey.keys)).compactMap { snapshotsByKey[$0] }
    }

    @ViewBuilder
    private func dashboardCard(_ item: DashboardCardItem) -> some View {
        Group {
            if let route = item.navigationRoute {
                NavigationLink(value: route) {
                    item.cardView(isRefreshing: appState.isSyncing)
                }
            } else {
                item.cardView(isRefreshing: appState.isSyncing)
            }
        }
        .buttonStyle(.plain)
        .overlay(alignment: .top) { cardGrip(key: item.id, label: item.title) }
        .reorderItem(item.id, controller: cardReorder)
    }

    private var emptyDashboardState: some View {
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

    private var sharedControlPill: some View {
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
    private var compactLayoutMenu: some View {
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

    private var compactLayoutIconName: String {
        switch layoutModeStore.mode {
        case .standard: return "rectangle.compress.vertical"
        case .compact: return "rectangle.expand.vertical"
        case .compactPeriod: return "clock.arrow.circlepath"
        }
    }

    private func controlPillButton<Label: View>(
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

    #if os(iOS)
    @MainActor private func takeQuotaCardScreenshot() {
        // Create a sample quota card view for screenshot
        // Using the first available snapshot or a mock one
        let sampleSnapshot = appState.snapshots.first ?? MockData.claudeSnapshot
        let quotaCard = QuotaCardView(snapshot: sampleSnapshot)
            .frame(width: 320) // Fixed width for consistent screenshot
            .environmentObject(appState)

        // Convert SwiftUI view to UIImage
        let hostingController = UIHostingController(rootView: quotaCard)
        hostingController.view.frame = CGRect(x: 0, y: 0, width: 320, height: 200)
        hostingController.view.layoutIfNeeded()

        let renderer = UIGraphicsImageRenderer(size: hostingController.view.bounds.size)
        let image = renderer.image { ctx in
            hostingController.view.drawHierarchy(in: hostingController.view.bounds, afterScreenUpdates: true)
        }

        saveQuotaCardScreenshot(image)
    }

    @MainActor private func saveQuotaCardScreenshot(_ image: UIImage) {
        handlePhotoLibraryAuthorization(
            PHPhotoLibrary.authorizationStatus(for: .addOnly),
            image: image
        )
    }

    @MainActor private func handlePhotoLibraryAuthorization(
        _ status: PHAuthorizationStatus,
        image: UIImage
    ) {
        switch status {
        case .authorized, .limited:
            writeQuotaCardScreenshot(image)
        case .notDetermined:
            PHPhotoLibrary.requestAuthorization(for: .addOnly) { status in
                Task { @MainActor in
                    handlePhotoLibraryAuthorization(status, image: image)
                }
            }
        case .denied, .restricted:
            screenshotSaveAlert = ScreenshotSaveAlert(
                title: "Photos Access Needed",
                message: "Allow Limit Counter to add photos in Settings before saving a quota-card screenshot.",
                offersSettings: true
            )
        @unknown default:
            screenshotSaveAlert = ScreenshotSaveAlert(
                title: "Could Not Save Screenshot",
                message: "Photos access is unavailable on this device.",
                offersSettings: false
            )
        }
    }

    @MainActor private func writeQuotaCardScreenshot(_ image: UIImage) {
        PHPhotoLibrary.shared().performChanges({
            PHAssetChangeRequest.creationRequestForAsset(from: image)
        }) { success, error in
            Task { @MainActor in
                screenshotSaveAlert = ScreenshotSaveAlert(
                    title: success ? "Screenshot Saved" : "Could Not Save Screenshot",
                    message: success
                        ? "The quota-card screenshot was added to your photo library."
                        : error?.localizedDescription ?? "Photos could not save the quota-card screenshot.",
                    offersSettings: false
                )
            }
        }
    }

    @MainActor private func openAppSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
    #endif
}
