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
    @EnvironmentObject var appState: AppStateStore
    @StateObject var visibilityStore = ProviderVisibilityStore.shared
    @StateObject var orderStore = ProviderCardOrderStore.shared
    @StateObject var layoutModeStore = DashboardLayoutModeStore.shared
    /// Drags of whole cards; each compact block and period section runs its own.
    @StateObject var cardReorder = ReorderController()
    @StateObject var reorderAutoscroller = ReorderAutoscroller()
    @State var showSettings = false
    #if os(macOS)
    @ObservedObject var setupPresenter = ProviderSetupPresenter.shared
    #endif
    @State var navigationPath = NavigationPath()
    @AppStorage("dashboardRefreshIntervalSeconds") var dashboardRefreshIntervalSeconds: Int = 60
    #if os(iOS)
    @State var screenshotSaveAlert: ScreenshotSaveAlert?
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

    func openModelUsage() {
        navigationPath = NavigationPath()
        navigationPath.append(DashboardRoute.modelUsage)
        appState.pendingModelUsageNavigation = false
    }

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

    func openSettings() {
        #if os(macOS)
        // One surface on macOS: providers and preferences are both pages in the
        // setup window, which the presenter owns and sizes.
        setupPresenter.configure(appState: appState)
        setupPresenter.present()
        #else
        showSettings = true
        #endif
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

    /// The meters card in the compact layouts' card stack; it is not dragged
    /// itself, but the heatmap can be dropped above or below it.
    static let compactMetersKey = "compact-meters"

    #if os(iOS)
    @MainActor func takeQuotaCardScreenshot() {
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

    @MainActor func saveQuotaCardScreenshot(_ image: UIImage) {
        handlePhotoLibraryAuthorization(
            PHPhotoLibrary.authorizationStatus(for: .addOnly),
            image: image
        )
    }

    @MainActor func handlePhotoLibraryAuthorization(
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

    @MainActor func writeQuotaCardScreenshot(_ image: UIImage) {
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

    @MainActor func openAppSettings() {
        guard let url = URL(string: UIApplication.openSettingsURLString) else { return }
        UIApplication.shared.open(url)
    }
    #endif
}
