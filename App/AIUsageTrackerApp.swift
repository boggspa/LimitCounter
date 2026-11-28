import SwiftUI
import UserNotifications
#if os(iOS)
import BackgroundTasks
import UIKit
#endif

@main
struct AIUsageTrackerApp: App {

    @Environment(\.scenePhase) private var scenePhase

    #if os(iOS)
    @UIApplicationDelegateAdaptor private var appDelegate: IOSAppDelegate
    #endif
    @StateObject private var appState = AppStateStore()
    #if os(macOS)
    @State private var menuBarController: MenuBarController?
    @State private var notificationCoordinator: MacNotificationCoordinator?
    #endif

    var body: some Scene {
        WindowGroup(id: "dashboard") {
            DashboardView()
                .environmentObject(appState)
                .preferredColorScheme(.dark)
                .task {
                    #if os(iOS)
                    appDelegate.appState = appState
                    appDelegate.scheduleBackgroundRefresh()
                    #endif
                    await appState.bootstrap()
                    #if os(macOS)
                    appState.bootstrapHeadless()
                    if menuBarController == nil {
                        menuBarController = MenuBarController(appState: appState)
                    }
                    if notificationCoordinator == nil {
                        notificationCoordinator = MacNotificationCoordinator(appState: appState)
                        await notificationCoordinator?.bootstrap()
                    }
                    #endif
                }
                .onChange(of: appState.snapshots) { _ in
                    #if os(macOS)
                    menuBarController?.updateMenu()
                    #endif
                }
                .onChange(of: appState.isHeadlessMode) { _ in
                    #if os(macOS)
                    menuBarController?.updateMenu()
                    #endif
                }
                .onChange(of: scenePhase) { phase in
                    #if os(iOS)
                    if phase == .active {
                        Task { await appState.refresh() }
                    }
                    #endif
                }
        }
        #if os(macOS)
        .windowStyle(.hiddenTitleBar)
        .defaultSize(width: 920, height: 640)
        #endif
    }
}

#if os(iOS)
#endif

#if os(macOS)
#endif
