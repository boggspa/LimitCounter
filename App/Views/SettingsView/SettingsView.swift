import SwiftUI
import WidgetKit
#if os(macOS)
import AppKit
import UniformTypeIdentifiers
#elseif os(iOS)
import UIKit
#endif

// MARK: - SettingsView
struct SettingsView: View {
    /// True when hosted as the setup sheet's Preferences page. The sheet
    /// supplies the window chrome and the glass, so this drops its own
    /// `NavigationStack` and backdrop rather than stacking a second set.
    var isEmbedded: Bool = false

    @StateObject var visibilityStore = ProviderVisibilityStore.shared
    @StateObject var monthlyBudgetStore = ProviderMonthlyBudgetStore.shared
    @AppStorage("dashboardRefreshIntervalSeconds") var dashboardRefreshIntervalSeconds: Int = 60
    @State var requestedRefreshIntervalMinutes = UsageRefreshCadence.requestedRefreshIntervalMinutes
    @State var cloudSyncDebug = CloudSyncDebugInfo.placeholder
    @State var isRefreshingCloudSync = false
    @State var isRepairingSubscriptions = false
    @State var cloudSyncActionMessage: String?
    @State var showRawDataDebug = false

    @ViewBuilder
    var body: some View {
        if isEmbedded {
            if showRawDataDebug {
                RawDataDebugView(onClose: { showRawDataDebug = false })
            } else {
                settingsList
            }
        } else {
            NavigationStack {
                ZStack {
                    LiquidGlassBackdrop(intensity: .settings)
                    settingsList
                }
            }
        }
    }

}


// MARK: - Raw Data Debug View






// MARK: - Row



