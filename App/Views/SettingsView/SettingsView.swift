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



struct CloudSyncDebugRow: View {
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

struct CloudSyncOperationStateView: View {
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

func formatCloudSyncDebugDate(_ date: Date) -> String {
    date.formatted(date: .abbreviated, time: .shortened)
}

// MARK: - Row

struct ProviderVisibilitySettingsRow: View {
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

struct ProviderMonthlyBudgetSettingsRow: View {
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
struct AGBenchDataSourceRow: View {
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
