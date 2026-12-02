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
    var settingsList: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text("Use only credentials you intentionally enter or export yourself.")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.primary)

                    Text("The app caches normalized quota snapshots for widgets, but it should not read browser cookies, hidden sessions, or credentials belonging to other apps.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
                .listRowBackground(Color.white.opacity(0.04))
            }

            #if os(iOS)
            Section("Sync") {
                VStack(alignment: .leading, spacing: 8) {
                    Text("This iPhone is a viewer.")
                        .font(.footnote.weight(.semibold))
                        .foregroundStyle(.primary)

                    Text("Configure providers and read local quota sources on the Mac app. iPhone reads the last status the Mac published through iCloud.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.vertical, 4)
            }
            .listRowBackground(Color.white.opacity(0.04))
            #endif

            Section("iCloud Sync") {
                CloudSyncDebugRow(title: "Role", value: cloudSyncDebug.roleTitle)
                CloudSyncDebugRow(
                    title: "iCloud",
                    value: cloudSyncDebug.accountStatusTitle,
                    valueColor: cloudSyncDebug.accountHealthy ? .green : .secondary
                )
                CloudSyncDebugRow(title: "Cached snapshots", value: "\(cloudSyncDebug.cachedSnapshotCount)")

                #if os(iOS)
                if let notificationsStatusTitle = cloudSyncDebug.notificationsStatusTitle {
                    CloudSyncDebugRow(title: "Alerts", value: notificationsStatusTitle)
                }
                CloudSyncDebugRow(
                    title: "Subscriptions",
                    value: cloudSyncDebug.subscriptionVersion > 0
                        ? "Installed (v\(cloudSyncDebug.subscriptionVersion))"
                        : "Not installed"
                )
                CloudSyncOperationStateView(title: "Last fetch", state: cloudSyncDebug.fetchState)
                CloudSyncOperationStateView(title: "Subscription check", state: cloudSyncDebug.subscriptionState)
                CloudSyncDebugRow(
                    title: "Last push",
                    value: cloudSyncDebug.lastRemoteNotificationAt.map(formatCloudSyncDebugDate) ?? "Not yet received"
                )
                #else
                CloudSyncOperationStateView(title: "Last publish", state: cloudSyncDebug.publishState)
                #endif

                if let cloudSyncActionMessage {
                    Text(cloudSyncActionMessage)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }

                HStack(spacing: 12) {
                    Button {
                        Task {
                            await refreshCloudSyncDebug()
                        }
                    } label: {
                        if isRefreshingCloudSync {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Text("Refresh Sync Status")
                        }
                    }
                    .disabled(isRefreshingCloudSync || isRepairingSubscriptions)

                    #if os(iOS)
                    Button {
                        Task {
                            await repairViewerSubscriptions()
                        }
                    } label: {
                        if isRepairingSubscriptions {
                            ProgressView()
                                .controlSize(.small)
                        } else {
                            Text("Repair Subscriptions")
                        }
                    }
                    .disabled(isRefreshingCloudSync || isRepairingSubscriptions)
                    #endif
                }

                Text(cloudSyncHelpText)
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            }
            .listRowBackground(Color.white.opacity(0.04))

            Section("Refresh") {
                Picker("Dashboard refresh", selection: $dashboardRefreshIntervalSeconds) {
                    Text("15 seconds").tag(15)
                    Text("30 seconds").tag(30)
                    Text("60 seconds").tag(60)
                    Text("90 seconds").tag(90)
                    Text("120 seconds").tag(120)
                }
                .pickerStyle(.menu)

                Text("This controls how often the dashboard refreshes visible status while the app is open.")
                    .font(.caption)
                    .foregroundStyle(.secondary)

                Picker(requestedRefreshPickerTitle, selection: $requestedRefreshIntervalMinutes) {
                    ForEach(UsageRefreshCadence.allowedIntervalMinutes, id: \.self) { minutes in
                        Text(UsageRefreshCadence.intervalLabel(for: minutes)).tag(minutes)
                    }
                }
                .pickerStyle(.menu)
                .onChange(of: requestedRefreshIntervalMinutes) { newValue in
                    updateRequestedRefreshInterval(to: newValue)
                }

                Text(requestedRefreshHelpText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .listRowBackground(Color.white.opacity(0.04))

            #if os(iOS)
            Section("Dashboard Services") {
                ForEach(ProviderID.userFacingCases) { providerID in
                    ProviderVisibilitySettingsRow(
                        providerID: providerID,
                        isVisible: visibilityStore.binding(for: providerID)
                    )
                }
            }
            .listRowBackground(Color.white.opacity(0.04))
            #endif

            Section("Dashboard Extras") {
                ProviderVisibilitySettingsRow(
                    providerID: .heatmap,
                    isVisible: visibilityStore.binding(for: .heatmap)
                )
            }
            .listRowBackground(Color.white.opacity(0.04))

            Section("Monthly Budgets") {
                ForEach(monthlyBudgetRows) { row in
                    ProviderMonthlyBudgetSettingsRow(
                        providerID: row.providerID,
                        budgetStore: monthlyBudgetStore
                    )
                }

                Text("Budgets are local monthly USD targets used for projected spend and threshold callouts.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .listRowBackground(Color.white.opacity(0.04))

            Section("Debug") {
                Button {
                    showRawDataDebug = true
                } label: {
                    Text("Show Raw Snapshot Data")
                        .foregroundStyle(.primary)
                }

                Text("Inspect the raw data being counted for each provider, including events and timestamps.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .listRowBackground(Color.white.opacity(0.04))

            #if os(macOS)
            // Providers themselves live in the setup sheet's rail. What
            // remains here is the one grant that belongs to no single
            // provider: four of them read it.
            Section("Local Activity Folders") {
                ForEach(LocalActivityFolder.allCases) { folder in
                    LocalActivityFolderRow(folder: folder)
                }
            }
            Section("Shared Data Sources") {
                AGBenchDataSourceRow()
                    .listRowBackground(Color.white.opacity(0.03))
                ProviderHubUsageSourceRow()
                    .listRowBackground(Color.white.opacity(0.03))
            }
            #endif
        }
        .scrollContentBackground(.hidden)
        .navigationTitle("Settings")
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .task {
            await refreshCloudSyncDebug()
        }
        // Only the standalone (iOS) presentation raises this as a sheet; inside
        // the setup sheet it is a page, so nothing stacks.
        .sheet(isPresented: Binding(
            get: { !isEmbedded && showRawDataDebug },
            set: { showRawDataDebug = $0 }
        )) {
            RawDataDebugView()
        }
    }
}
