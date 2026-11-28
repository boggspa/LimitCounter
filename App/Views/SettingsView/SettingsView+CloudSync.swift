import SwiftUI
import WidgetKit
#if os(macOS)
import AppKit
import UniformTypeIdentifiers
#elseif os(iOS)
import UIKit
#endif


// MARK: - SettingsView (extension)

extension SettingsView {
    var monthlyBudgetRows: [SettingsProviderRowIdentity] {
        ProviderID.userFacingCases.map { SettingsProviderRowIdentity(section: "budget", providerID: $0) }
    }
    var requestedRefreshPickerTitle: String {
        #if os(iOS)
        "Background/widget refresh"
        #else
        "Widget timeline refresh"
        #endif
    }
    var requestedRefreshHelpText: String {
        #if os(iOS)
        "CloudKit pushes still update the iPhone as soon as iOS delivers them. This is the requested fallback cadence for iPhone background fetch and widget timeline reloads; iOS may throttle it."
        #else
        "Widgets request fresh timelines at this cadence. The Mac app still reloads widgets immediately after local data refreshes."
        #endif
    }
    func updateRequestedRefreshInterval(to minutes: Int) {
        UsageRefreshCadence.setRequestedRefreshIntervalMinutes(minutes)
        WidgetCenter.shared.reloadAllTimelines()

        #if os(iOS)
        (UIApplication.shared.delegate as? IOSAppDelegate)?.scheduleBackgroundRefresh()
        #endif
    }
    func refreshCloudSyncDebug() async {
        guard !isRefreshingCloudSync else { return }
        isRefreshingCloudSync = true
        defer { isRefreshingCloudSync = false }

        cloudSyncActionMessage = nil
        cloudSyncDebug = await CloudKitSyncService.shared.loadDebugInfo()
    }
    func repairViewerSubscriptions() async {
        guard !isRepairingSubscriptions else { return }
        isRepairingSubscriptions = true
        defer { isRepairingSubscriptions = false }

        do {
            try await CloudKitSyncService.shared.reinstallViewerSubscriptions()
            cloudSyncActionMessage = "Viewer subscriptions reinstalled."
        } catch {
            cloudSyncActionMessage = error.localizedDescription
        }

        cloudSyncDebug = await CloudKitSyncService.shared.loadDebugInfo()
    }
    var cloudSyncHelpText: String {
        #if os(iOS)
        "Use this section to confirm the iPhone can see iCloud, has viewer subscriptions installed, and has fetched at least one Mac-published snapshot."
        #else
        "Use this section to confirm the Mac can see iCloud and is successfully publishing normalized status snapshots after local refreshes."
        #endif
    }
}
