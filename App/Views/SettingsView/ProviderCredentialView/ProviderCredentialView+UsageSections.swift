import SwiftUI
import WidgetKit
#if os(macOS)
import AppKit
import UniformTypeIdentifiers
#elseif os(iOS)
import UIKit
#endif


// MARK: - ProviderCredentialView (extension)

extension ProviderCredentialView {
    /// The admin key that reads a Console / organisation API bill. It is a
    /// separate credential from the seat's own token: it reads spend, never
    /// runs anything, and stays in Keychain beside the account's fields.
    @ViewBuilder
    var apiUsageReportingFields: some View {
        if providerID == .claude {
            SecureField(
                "Anthropic Admin API key (usage reporting, optional)",
                text: extraFieldBinding(APIUsageCredentialField.anthropicAdminKey)
            )
                .autocorrectionDisabled()
            #if os(iOS)
                .textInputAutocapitalization(.never)
            #endif
            Text("Shows the Console organisation's API spend in USD under Usage Credits as \"Claude · Console API\", even when Claude Code is signed out. Use an Admin API key (`sk-ant-admin01-…`) from Console → Settings → Organization, or an equivalent Admin API credential. Individual accounts and workspace keys cannot read this report. The credential stays in Keychain and is sent only to api.anthropic.com.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
            TextField("Prepaid amount (USD, optional)", text: extraFieldBinding(APIUsageCredentialField.anthropicPrepaidAmountUSD))
                .onChange(of: storedExtraFields[APIUsageCredentialField.anthropicPrepaidAmountUSD]) { value in
                    if value?.isEmpty == false, storedExtraFields[APIUsageCredentialField.anthropicPrepaidStartDate] == nil {
                        storedExtraFields[APIUsageCredentialField.anthropicPrepaidStartDate] = ClaudePrepaidTracking.dateString(APIUsagePeriod.utcMonthToDate(now: Date()).start)
                    }
                }
            if storedExtraFields[APIUsageCredentialField.anthropicPrepaidAmountUSD]?.isEmpty == false {
                DatePicker("Track spend from (UTC)", selection: claudePrepaidStartBinding, in: ...Date(), displayedComponents: .date)
                    .environment(\.timeZone, TimeZone(secondsFromGMT: 0) ?? .current)
                if ClaudePrepaidTracking.amount(in: ProviderCredential(extraFields: storedExtraFields)) == nil {
                    Text("Enter a non-negative USD amount, for example 25.00.")
                        .font(.caption)
                        .foregroundStyle(.orange)
                }
            }
            Text("Optional: enter the prepaid funds available at the start of the selected UTC day, including later top-ups. The row estimates what remains after organisation-wide spend since that date and shows the spend underneath. Clear the amount to show month-to-date spend. Anthropic reports USD; refunds and credit adjustments are not included in this estimate.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        } else {
            SecureField(
                "OpenAI admin API key (usage reporting, optional)",
                text: extraFieldBinding(APIUsageCredentialField.openAIAdminKey)
            )
                .autocorrectionDisabled()
            #if os(iOS)
                .textInputAutocapitalization(.never)
            #endif
            TextField(
                "OpenAI project ID (optional, proj_…)",
                text: extraFieldBinding(APIUsageCredentialField.openAIProjectID)
            )
                .autocorrectionDisabled()
            #if os(iOS)
                .textInputAutocapitalization(.never)
            #endif
            Text("Reads the organisation's month-to-date costs so API spend shows under Usage Credits as \"Codex · OpenAI API\". Use an admin key from platform.openai.com → Settings → Organization → Admin keys; a project key cannot read costs. Leave the project ID blank for the whole organisation. The key is stored in Keychain and sent only to api.openai.com.")
                .font(.caption)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
    var claudePrepaidStartBinding: Binding<Date> {
        Binding(
            get: {
                storedExtraFields[APIUsageCredentialField.anthropicPrepaidStartDate]
                    .flatMap(ClaudePrepaidTracking.startDate) ?? APIUsagePeriod.utcMonthToDate(now: Date()).start
            },
            set: { storedExtraFields[APIUsageCredentialField.anthropicPrepaidStartDate] = ClaudePrepaidTracking.dateString($0) }
        )
    }
    func extraFieldBinding(_ key: String, defaultValue: String = "") -> Binding<String> {
        Binding(
            get: { storedExtraFields[key] ?? defaultValue },
            set: { value in
                ProviderSetupPolicy.setExtraField(key, to: value, in: &storedExtraFields)
            }
        )
    }
    @ViewBuilder
    var codexTelemetrySection: some View {
        Section("Codex Local Activity") {
            VStack(alignment: .leading, spacing: 6) {
                Text("Local Codex logs supply the expanded card details and activity heatmap entries for Codex. Grant the `~/.codex` folder for the most reliable heatmap history.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)

                if codexTelemetryHasCredential {
                    Label(codexTelemetrySaved ? "Local activity access saved" : "Local activity access configured", systemImage: "checkmark.circle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.green)

                    if !codexTelemetryEndpoint.isEmpty {
                        Text(codexTelemetryEndpoint)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(2)
                            .truncationMode(.middle)
                    }
                }
            }
            .padding(.vertical, 2)

            if !codexTelemetryDetectedCredentials.isEmpty {
                ForEach(codexTelemetryDetectedCredentials) { detected in
                    Button(action: { importCodexTelemetryCredential(detected) }) {
                        HStack(spacing: 10) {
                            Image(systemName: "doc.badge.arrow.up")
                            VStack(alignment: .leading, spacing: 2) {
                                Text(detected.description)
                                    .font(.subheadline)
                                Text(detected.fileURL.lastPathComponent)
                                    .font(.caption)
                                    .foregroundStyle(.secondary)
                                    .lineLimit(1)
                            }
                            Spacer(minLength: 8)
                            Image(systemName: "arrow.right.circle.fill")
                                .foregroundStyle(accent)
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                    }
                    .foregroundStyle(.primary)
                }
            }

            Button(action: importCodexTelemetryFromFile) {
                HStack {
                    Image(systemName: "folder.badge.plus")
                    Text("Select Codex log folder...")
                    Spacer()
                }
            }
            .foregroundStyle(accent)

            if codexTelemetryHasCredential {
                Button(role: .destructive, action: deleteCodexTelemetryCredential) {
                    HStack {
                        Spacer()
                        Text("Remove Local Activity Access")
                        Spacer()
                    }
                }
            }
        }
        .padding(.horizontal, 12)
        .listRowBackground(Color.white.opacity(0.04))
    }
}
