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

    @StateObject private var visibilityStore = ProviderVisibilityStore.shared
    @StateObject private var monthlyBudgetStore = ProviderMonthlyBudgetStore.shared
    @AppStorage("dashboardRefreshIntervalSeconds") private var dashboardRefreshIntervalSeconds: Int = 60
    @State private var requestedRefreshIntervalMinutes = UsageRefreshCadence.requestedRefreshIntervalMinutes
    @State private var cloudSyncDebug = CloudSyncDebugInfo.placeholder
    @State private var isRefreshingCloudSync = false
    @State private var isRepairingSubscriptions = false
    @State private var cloudSyncActionMessage: String?
    @State private var showRawDataDebug = false

    private var monthlyBudgetRows: [SettingsProviderRowIdentity] {
        ProviderID.userFacingCases.map { SettingsProviderRowIdentity(section: "budget", providerID: $0) }
    }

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

    private var settingsList: some View {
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

    private var requestedRefreshPickerTitle: String {
        #if os(iOS)
        "Background/widget refresh"
        #else
        "Widget timeline refresh"
        #endif
    }

    private var requestedRefreshHelpText: String {
        #if os(iOS)
        "CloudKit pushes still update the iPhone as soon as iOS delivers them. This is the requested fallback cadence for iPhone background fetch and widget timeline reloads; iOS may throttle it."
        #else
        "Widgets request fresh timelines at this cadence. The Mac app still reloads widgets immediately after local data refreshes."
        #endif
    }

    private func updateRequestedRefreshInterval(to minutes: Int) {
        UsageRefreshCadence.setRequestedRefreshIntervalMinutes(minutes)
        WidgetCenter.shared.reloadAllTimelines()

        #if os(iOS)
        (UIApplication.shared.delegate as? IOSAppDelegate)?.scheduleBackgroundRefresh()
        #endif
    }

    private func refreshCloudSyncDebug() async {
        guard !isRefreshingCloudSync else { return }
        isRefreshingCloudSync = true
        defer { isRefreshingCloudSync = false }

        cloudSyncActionMessage = nil
        cloudSyncDebug = await CloudKitSyncService.shared.loadDebugInfo()
    }

    private func repairViewerSubscriptions() async {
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

    private var cloudSyncHelpText: String {
        #if os(iOS)
        "Use this section to confirm the iPhone can see iCloud, has viewer subscriptions installed, and has fetched at least one Mac-published snapshot."
        #else
        "Use this section to confirm the Mac can see iCloud and is successfully publishing normalized status snapshots after local refreshes."
        #endif
    }
}

private struct SettingsProviderRowIdentity: Identifiable {
    let id: String
    let providerID: ProviderID

    init(section: String, providerID: ProviderID) {
        self.id = "\(section).\(providerID.rawValue)"
        self.providerID = providerID
    }
}

// MARK: - Raw Data Debug View

struct RawDataDebugView: View {
    /// Set when hosted as a page inside the setup sheet, where `dismiss` would
    /// tear the whole sheet down instead of returning to Preferences.
    var onClose: (() -> Void)?

    @Environment(\.dismiss) private var dismiss
    @State private var selectedProvider: ProviderID?

    private func close() {
        if let onClose { onClose() } else { dismiss() }
    }

    private let store = QuotaSnapshotStore.shared
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    var body: some View {
        NavigationStack {
                      List {
                if let selectedProvider {
                    providerDetailSection(selectedProvider)
                } else {
                    providerListSection
                }
            }
            .navigationTitle(selectedProvider?.rawValue ?? "Raw Snapshot Data")
            #if os(iOS)
            .navigationBarTitleDisplayMode(.inline)
            #endif
            .toolbar {
                if selectedProvider != nil {
                    Button("Back") {
                        selectedProvider = nil
                    }
                }
                Button("Done") {
                    close()
                }
            }
        }
        .frame(minWidth: 600, minHeight: 400)
    }

    private var providerListSection: some View {
        Section {
            ForEach(ProviderID.allCases, id: \.self) { providerID in
                Button {
                    selectedProvider = providerID
                } label: {
                    HStack {
                        Text(providerID.rawValue)
                            .foregroundStyle(.primary)
                        Spacer()
                        Image(systemName: "chevron.right")
                            .foregroundStyle(.secondary)
                            .font(.caption)
                    }
                }
            }
        } header: {
            Text("Select a provider to inspect")
        }
    }

    private func providerDetailSection(_ providerID: ProviderID) -> some View {
        let snapshot = store.snapshot(for: providerID)

        return Group {
            Section(header: Text("Overview")) {
                if let snapshot {
                    InfoRow(label: "Provider", value: snapshot.providerID.rawValue)
                    InfoRow(label: "Display Name", value: snapshot.displayName)
                    InfoRow(label: "Plan", value: snapshot.displayPlanName ?? "N/A")
                    InfoRow(label: "Fetch State", value: snapshot.fetchState.rawValue)
                    InfoRow(label: "Fetched At", value: formatDate(snapshot.fetchedAt))
                    InfoRow(label: "Windows", value: "\(snapshot.windows.count)")
                    InfoRow(label: "Stats", value: "\(snapshot.stats.count)")
                    InfoRow(label: "Analytics Buckets", value: "\(snapshot.analyticsBuckets.count)")
                    InfoRow(label: "Events", value: "\(snapshot.events.count)")
                    InfoRow(label: "Signals", value: "\(snapshot.signals.count)")
                } else {
                    Text("No snapshot data available")
                        .foregroundStyle(.secondary)
                }
            }

            if let snapshot, !snapshot.events.isEmpty {
                Section(header: Text("Events (Recent 50)")) {
                    ForEach(Array(snapshot.events.prefix(50)), id: \.id) { event in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(formatDate(event.timestamp))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                if let tokens = event.tokens {
                                    Text("\(Int(tokens)) tokens")
                                        .font(.caption)
                                        .foregroundStyle(.secondary)
                                }
                            }
                            if let model = event.model {
                                Text(model)
                                    .font(.caption2)
                                    .foregroundStyle(.primary)
                            }
                            Text(event.type.rawValue)
                                .font(.caption2)
                                .foregroundStyle(.tertiary)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            if let snapshot, !snapshot.analyticsBuckets.isEmpty {
                Section(header: Text("Analytics Buckets (Recent 50)")) {
                    ForEach(Array(snapshot.analyticsBuckets.prefix(50)), id: \.id) { bucket in
                        VStack(alignment: .leading, spacing: 4) {
                            HStack {
                                Text(formatDate(bucket.startDate))
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text(bucket.source.rawValue)
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                            Text(bucket.model ?? bucket.note ?? "All usage")
                                .font(.caption2)
                                .foregroundStyle(.primary)
                            Text("\(bucket.totalTokens.compactString) tokens - \(bucket.requests.compactString) requests - \(formattedMetricValue(bucket.costUSD ?? 0, unit: "$"))")
                                .font(.caption2)
                                .foregroundStyle(.secondary)
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            if let snapshot, !snapshot.stats.isEmpty {
                Section(header: Text("Stats")) {
                    ForEach(snapshot.stats, id: \.label) { stat in
                        InfoRow(label: stat.label, value: "\(stat.value) \(stat.unit)")
                    }
                }
            }

            if let snapshot, !snapshot.windows.isEmpty {
                Section(header: Text("Windows")) {
                    ForEach(snapshot.windows, id: \.self) { window in
                        VStack(alignment: .leading, spacing: 4) {
                            Text(window.label)
                                .font(.caption)
                                .foregroundStyle(.primary)
                            if let total = window.total {
                                Text("\(Int(window.used)) / \(Int(total)) \(window.unit)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            } else {
                                Text("\(Int(window.used)) \(window.unit)")
                                    .font(.caption2)
                                    .foregroundStyle(.secondary)
                            }
                            if let resetDate = window.resetDate {
                                Text("Resets: \(formatDate(resetDate))")
                                    .font(.caption2)
                                    .foregroundStyle(.tertiary)
                            }
                        }
                        .padding(.vertical, 2)
                    }
                }
            }

            Section(header: Text("Raw JSON")) {
                if let snapshot, let data = try? encoder.encode(snapshot),
                   let jsonString = String(data: data, encoding: .utf8) {
                    Text(jsonString)
                        .font(.system(.caption, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxHeight: 300, alignment: .topLeading)
                }
            }
        }
    }

    private func formatDate(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .short
        formatter.timeStyle = .medium
        return formatter.string(from: date)
    }
}

private struct InfoRow: View {
    let label: String
    let value: String

    var body: some View {
        HStack {
            Text(label)
                .foregroundStyle(.secondary)
            Spacer()
            Text(value)
                .foregroundStyle(.primary)
        }
    }
}

private struct CloudSyncDebugRow: View {
    let title: String
    let value: String
    var valueColor: Color = .primary

    var body: some View {
        HStack(alignment: .top, spacing: 12) {
            Text(title)
                .foregroundStyle(.secondary)

            Spacer(minLength: 12)

            Text(value)
                .foregroundStyle(valueColor)
                .multilineTextAlignment(.trailing)
        }
        .padding(.vertical, 2)
    }
}

private struct CloudSyncOperationStateView: View {
    let title: String
    let state: CloudSyncOperationDebugState

    var body: some View {
        VStack(alignment: .leading, spacing: 4) {
            CloudSyncDebugRow(title: title, value: summaryText)

            if let error = state.lastErrorDescription {
                Text(error)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.vertical, 2)
    }

    private var summaryText: String {
        if let lastSuccessAt = state.lastSuccessAt {
            return "OK · \(formatCloudSyncDebugDate(lastSuccessAt))"
        }

        if let lastAttemptAt = state.lastAttemptAt {
            return "Attempted · \(formatCloudSyncDebugDate(lastAttemptAt))"
        }

        return "Not yet"
    }
}

private func formatCloudSyncDebugDate(_ date: Date) -> String {
    date.formatted(date: .abbreviated, time: .shortened)
}

// MARK: - Row

private struct ProviderVisibilitySettingsRow: View {
    let providerID: ProviderID
    let isVisible: Binding<Bool>

    private var accent: Color { Color(hex: providerID.accentColorHex) }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            ProviderBrandIconView(providerID: providerID, size: 24)

            VStack(alignment: .leading, spacing: 3) {
                Text(providerID.displayName)
                    .foregroundStyle(.primary)

                Text(providerID.configurationDescription)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 12)

            Toggle(isOn: isVisible) {
                Text("Shown on Dashboard")
                    .font(.caption2.weight(.semibold))
            }
            .labelsHidden()
            .toggleStyle(.switch)
            .tint(accent)
        }
        .padding(.vertical, 4)
    }
}

private struct ProviderMonthlyBudgetSettingsRow: View {
    let providerID: ProviderID
    @ObservedObject var budgetStore: ProviderMonthlyBudgetStore
    @State private var budgetText = ""

    private var accent: Color { Color(hex: providerID.accentColorHex) }
    private var storedBudget: Double? { budgetStore.budgetUSD(for: providerID) }

    var body: some View {
        HStack(alignment: .center, spacing: 10) {
            ProviderBrandIconView(providerID: providerID, size: 24)

            VStack(alignment: .leading, spacing: 3) {
                Text(providerID.displayName)
                    .foregroundStyle(.primary)

                Text(storedBudget.map { "\(formattedMetricValue($0, unit: "$")) monthly target" } ?? "No monthly target")
                    .font(.caption2)
                    .foregroundStyle(.secondary)
            }

            Spacer(minLength: 12)

            HStack(spacing: 5) {
                Text("$")
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.secondary)

                TextField("None", text: $budgetText)
                    .textFieldStyle(.roundedBorder)
                    .multilineTextAlignment(.trailing)
                    .monospacedDigit()
                    .frame(width: 86)
                    #if os(iOS)
                    .keyboardType(.decimalPad)
                    #endif

                if storedBudget != nil || !budgetText.isEmpty {
                    Button {
                        budgetText = ""
                        budgetStore.setBudgetUSD(nil, for: providerID)
                    } label: {
                        Image(systemName: "xmark.circle.fill")
                            .font(.system(size: 13, weight: .semibold))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Clear monthly budget")
                }
            }
        }
        .padding(.vertical, 4)
        .onAppear {
            budgetText = budgetStore.formattedBudgetText(for: providerID)
        }
        .onChange(of: budgetText) { _, newValue in
            commitBudgetText(newValue)
        }
    }

    private func commitBudgetText(_ value: String) {
        let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.isEmpty {
            budgetStore.setBudgetUSD(nil, for: providerID)
            return
        }

        guard let parsed = ProviderMonthlyBudgetStore.parsedBudgetUSD(from: trimmed) else { return }
        budgetStore.setBudgetUSD(parsed, for: providerID)
    }
}

/// TaskWraith telemetry source row. Lets the user grant the app sandboxed
/// access to the TaskWraith app-support folder so providers can read
/// `usage.json` and surface TaskWraith-driven runs on the activity heatmap.
private struct AGBenchDataSourceRow: View {
    @State private var hasBookmark: Bool = AGBenchBookmarkStore.hasBookmark
    @State private var lastErrorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: hasBookmark ? "checkmark.seal.fill" : "shippingbox")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(hasBookmark ? Color.green : Color.secondary)

                VStack(alignment: .leading, spacing: 2) {
                    Text("TaskWraith")
                        .font(.system(size: 14, weight: .semibold))
                    Text(hasBookmark
                         ? "Connected - usage.json enriches activity and optional API spend estimates."
                         : "Not configured. Grant access for optional activity and spend-estimate enrichment.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }

            HStack(spacing: 8) {
                Button(hasBookmark ? "Re-grant Access" : "Grant Access") {
                    grantAccess()
                }
                .buttonStyle(.bordered)

                if hasBookmark {
                    Button("Remove") {
                        AGBenchBookmarkStore.clear()
                        hasBookmark = false
                        lastErrorMessage = nil
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)
                }
            }

            if let lastErrorMessage {
                Text(lastErrorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            Text("Pick the folder at: ~/Library/Application Support/taskwraith")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 4)
    }

    private func grantAccess() {
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.title = "Grant access to TaskWraith data"
        panel.message = "Select the TaskWraith data folder under ~/Library/Application Support/"
        panel.prompt = "Grant"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        // Default to the typical location so the user only has to click "Grant".
        let defaultURL = AGBenchBookmarkStore.suggestedDataDirectory
        if FileManager.default.fileExists(atPath: defaultURL.path) {
            panel.directoryURL = defaultURL
        }

        // `begin` rather than `runModal`: a modal run loop started from inside a
        // sheet freezes the sheet's layout and animation, and the Powerbox panel
        // orders relative to the app rather than to the sheet. Window-less
        // `begin` floats the panel above either host and blocks nothing.
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            if AGBenchBookmarkStore.save(url: url) {
                hasBookmark = true
                lastErrorMessage = nil
            } else {
                lastErrorMessage = "Failed to save bookmark. Try selecting the folder again."
            }
        }
        #endif
    }
}
