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
    var standardConfigBody: some View {
        // No backdrop of its own: the setup sheet paints the glass, and a
        // second one on top only muddies the first.
        Form {
            if !account.isPrimary {
                Section("Account") {
                    TextField("Label", text: $accountLabelDraft)
                        .onSubmit(commitAccountLabel)
                    Text(ProviderSetupPolicy.additionalAccountHint(for: providerID))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .padding(.horizontal, 12)
                .listRowBackground(Color.white.opacity(0.04))
            }

            Section("Connection") {
                VStack(alignment: .leading, spacing: 10) {
                    Text(providerID.integrationStatus.badgeTitle)
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 10)
                        .padding(.vertical, 6)
                        .background(accent.opacity(0.16), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                        .foregroundStyle(accent)

                    Text(providerID.configurationDescription)
                        .font(.subheadline)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 4)
                .padding(.horizontal, 12)
                .listRowBackground(Color.white.opacity(0.04))
            }

            // Show auto-detected credential files. They are the primary
            // account's: a second account is, by definition, somewhere else.
            if account.isPrimary, !providerDetectedCredentials.isEmpty {
                Section("Auto-Detected (\(providerDetectedCredentials.count) files found)") {
                    ForEach(providerDetectedCredentials) { detected in
                        Button(action: { importDetectedCredential(detected) }) {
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
                .padding(.horizontal, 12)
                .listRowBackground(Color.white.opacity(0.04))
            }

            // Import from file button (all providers)
            Section(importSectionTitle) {
                Button(action: importFromFile) {
                    HStack {
                        Image(systemName: "folder.badge.person.crop")
                        Text(importButtonTitle)
                        Spacer()
                    }
                }
                .foregroundStyle(accent)

                Text(importHelpText)
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
            .padding(.horizontal, 12)
            .listRowBackground(Color.white.opacity(0.04))

            if providerID == .openai, account.isPrimary {
                codexTelemetrySection
            }

            #if DEBUG
            Section("Debug Info") {
                Text("Account: \(account.rawValue)")
                    .font(.caption)
                Text("Detected files: \(providerDetectedCredentials.count)")
                    .font(.caption)
                ForEach(providerDetectedCredentials) { cred in
                    Text("- \(cred.providerID.rawValue): \(cred.fileURL.lastPathComponent)")
                        .font(.caption2)
                }
            }
            .listRowBackground(Color.white.opacity(0.04))
            #endif

            Section("Credentials You Control") {
                if providerID == .cursor || providerID == .x {
                    VStack(alignment: .leading, spacing: 10) {
                        Text(providerID == .x
                             ? "Connect the Cursor account in your X Subscription. Its session reads the weekly allowance shared by Cursor, Grok and Grok Bot. The app stores the session in Keychain."
                             : "Sign in to Cursor in the embedded browser to capture your current cursor.com session. The app stores only a normalized cookie header in Keychain.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        webSessionImportButton(
                            "Import Cursor web session...",
                            systemImage: "cursorarrow.rays"
                        ) {
                            activeWebImport = .cursor
                        }

                        if cursorSessionImported {
                            Label("Web session stored", systemImage: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                        }
                    }
                } else if providerID == .kimi {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Import a kimi.ai web session to add the shared monthly membership-credit meter and read the 5-hour meter as the kimi.ai account page shows it. Kimi Code API keys and CLI OAuth folders continue to provide the weekly meter, and the 5-hour meter when no web session answers.")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        webSessionImportButton(
                            "Import Kimi web session...",
                            systemImage: "moon.stars.fill"
                        ) {
                            activeWebImport = .kimi
                        }

                        if kimiWebSessionImported {
                            Label("Web session stored", systemImage: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                        }

                        SecureField(providerID.primaryCredentialLabel, text: $accessToken)
                            .autocorrectionDisabled()
                        #if os(iOS)
                            .textInputAutocapitalization(.never)
                        #endif
                    }
                } else if providerID == .ollama {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Sign into ollama.com in the embedded browser, or paste your `__Secure-session` cookie directly below:")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        webSessionImportButton(
                            "Import Ollama web session...",
                            systemImage: "circle.grid.2x2.fill"
                        ) {
                            activeWebImport = .ollama
                        }

                        if ollamaSessionImported {
                            Label("Web session stored", systemImage: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                        }

                        SecureField(providerID.primaryCredentialLabel, text: $accessToken)
                            .autocorrectionDisabled()
                        #if os(iOS)
                            .textInputAutocapitalization(.never)
                        #endif
                    }
                } else if providerID == .mistral {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Sign into admin.mistral.ai in the embedded browser to automatically track live API usage & Vibe Code usage quotas, or enter an Admin API key:")
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .fixedSize(horizontal: false, vertical: true)

                        webSessionImportButton(
                            "Import Mistral web session...",
                            systemImage: "m.square.fill"
                        ) {
                            activeWebImport = .mistral
                        }

                        if mistralSessionImported {
                            Label("Web session stored", systemImage: "checkmark.circle.fill")
                                .font(.caption)
                                .foregroundStyle(.green)
                        }

                        SecureField(providerID.primaryCredentialLabel, text: $accessToken)
                            .autocorrectionDisabled()
                        #if os(iOS)
                            .textInputAutocapitalization(.never)
                        #endif
                    }
                 } else if providerID == .meta {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Sign into dev.meta.ai in the embedded browser to automatically track your Meta API current balance and billing-period spend, or enter a manual billing anchor below:")
                             .font(.caption)
                             .foregroundStyle(.secondary)
                             .fixedSize(horizontal: false, vertical: true)

                        webSessionImportButton(
                             "Import Meta web session...",
                            systemImage: "infinity"
                         ) {
                            activeWebImport = .metaWeb
                         }

                        if metaWebSessionImported {
                            Label("Web session stored", systemImage: "checkmark.circle.fill")
                                 .font(.caption)
                                 .foregroundStyle(.green)
                         }

                        Text("Subscribed to Muse Code? Grant the Muse CLI so Limit Counter can read the subscription meters locally every 10 minutes — no browser session and no rate-limit risk:")
                             .font(.caption)
                             .foregroundStyle(.secondary)
                             .fixedSize(horizontal: false, vertical: true)

                        webSessionImportButton(
                             "Grant Muse CLI...",
                            systemImage: "terminal"
                         ) {
                            grantMuseCliAccess()
                         }

                        if museCliGranted {
                            Label("Muse CLI granted", systemImage: "checkmark.circle.fill")
                                 .font(.caption)
                                 .foregroundStyle(.green)
                         }

                        if let museCliProbeStatus {
                            HStack(spacing: 6) {
                                if isProbingMuseCli {
                                    ProgressView()
                                         .progressViewStyle(.circular)
                                         .controlSize(.small)
                                 }
                                Text(museCliProbeStatus)
                                     .font(.caption)
                                     .foregroundStyle(.secondary)
                                     .fixedSize(horizontal: false, vertical: true)
                             }
                         }

                        Text("An imported browser session supplies the subscription meters when configured (checked at most hourly). The CLI remains available without a browser import:")
                             .font(.caption)
                             .foregroundStyle(.secondary)
                             .fixedSize(horizontal: false, vertical: true)

                        webSessionImportButton(
                             "Import Muse Code subscription...",
                            systemImage: "speedometer"
                         ) {
                            activeWebImport = .museSubscription
                         }

                        if museSubscriptionImported {
                            Label("Subscription meters stored", systemImage: "checkmark.circle.fill")
                                 .font(.caption)
                                 .foregroundStyle(.green)
                         }

                        TextField(providerID.primaryCredentialLabel, text: $customEndpoint)
                             .autocorrectionDisabled()
                         #if os(iOS)
                             .textInputAutocapitalization(.never)
                         #endif
                     }
                 } else if providerID == .cerebras {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Sign into cloud.cerebras.ai in the embedded browser to automatically track your Cerebras current balance, or enter a manual billing anchor below:")
                             .font(.caption)
                             .foregroundStyle(.secondary)
                             .fixedSize(horizontal: false, vertical: true)

                        webSessionImportButton(
                             "Import Cerebras web session...",
                            systemImage: "cpu"
                         ) {
                            activeWebImport = .cerebras
                         }

                        if cerebrasWebSessionImported {
                            Label("Web session stored", systemImage: "checkmark.circle.fill")
                                 .font(.caption)
                                 .foregroundStyle(.green)
                         }

                        TextField(providerID.primaryCredentialLabel, text: $customEndpoint)
                             .autocorrectionDisabled()
                         #if os(iOS)
                             .textInputAutocapitalization(.never)
                         #endif
                     }
                  } else if providerID == .qwen {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Sign into Alibaba Cloud Model Studio in the embedded browser to automatically track your Qwen token plan quota, or enter a manual percent anchor below:")
                              .font(.caption)
                              .foregroundStyle(.secondary)
                              .fixedSize(horizontal: false, vertical: true)

                        webSessionImportButton(
                              "Import Qwen web session...",
                            systemImage: "q.circle.fill"
                          ) {
                            activeWebImport = .qwen
                          }

                        if qwenWebSessionImported {
                            Label("Web session stored", systemImage: "checkmark.circle.fill")
                                  .font(.caption)
                                  .foregroundStyle(.green)
                          }

                        TextField(providerID.primaryCredentialLabel, text: $customEndpoint)
                              .autocorrectionDisabled()
                          #if os(iOS)
                              .textInputAutocapitalization(.never)
                          #endif
                      }
                  } else if providerID == .mimo {
                    VStack(alignment: .leading, spacing: 8) {
                        Text("Sign into the Xiaomi MiMo console in the embedded browser to automatically track your plan quota meter, or enter a manual weekly-percent anchor below:")
                              .font(.caption)
                              .foregroundStyle(.secondary)
                              .fixedSize(horizontal: false, vertical: true)

                        webSessionImportButton(
                              "Import MiMo web session...",
                            systemImage: "m.circle.fill"
                          ) {
                            activeWebImport = .mimo
                          }

                        if mimoWebSessionImported {
                            Label("Web session stored", systemImage: "checkmark.circle.fill")
                                  .font(.caption)
                                  .foregroundStyle(.green)
                          }

                        TextField(providerID.primaryCredentialLabel, text: $customEndpoint)
                              .autocorrectionDisabled()
                          #if os(iOS)
                              .textInputAutocapitalization(.never)
                          #endif
                      }
                  } else if providerID == .minimax {
                    SecureField(providerID.primaryCredentialLabel, text: $accessToken)
                        .autocorrectionDisabled()
                    #if os(iOS)
                        .textInputAutocapitalization(.never)
                    #endif
                    Link("Open MiniMax Plan Details", destination: URL(string: "https://platform.minimax.io/console/plan")!)
                    Text("Copy the Subscription Key (sk-cp) from Plan Details. The 5-hour and weekly meters share your Token Plan quota across tools and models. A pay-as-you-go API key does not report subscription usage.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    SecureField("API key for Usage Credits (optional)", text: minimaxBalanceAPIKey)
                        .autocorrectionDisabled()
                    #if os(iOS)
                        .textInputAutocapitalization(.never)
                    #endif
                    Text("Add a pay-as-you-go API key (sk-api) to show your available account balance alongside the Token Plan meters. It is stored in Keychain and used only to read MiniMax's account balance. Leave the Subscription Key empty to monitor only the balance.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                  } else if providerID == .claude {
                    TextField(providerID.primaryCredentialLabel, text: $accessToken)
                         .autocorrectionDisabled()
                     #if os(iOS)
                         .textInputAutocapitalization(.never)
                     #endif
                 } else if usesLocalPathAsPrimaryCredential {
                    TextField(providerID.primaryCredentialLabel, text: $customEndpoint)
                        .autocorrectionDisabled()
                    #if os(iOS)
                        .textInputAutocapitalization(.never)
                    #endif
                } else {
                    SecureField(providerID.primaryCredentialLabel, text: $accessToken)
                        .autocorrectionDisabled()
                    #if os(iOS)
                        .textInputAutocapitalization(.never)
                    #endif
                }

                if let secondaryCredentialLabel = providerID.secondaryCredentialLabel {
                    if providerID == .claude {
                        SecureField(secondaryCredentialLabel, text: $accountIdentifier)
                            .autocorrectionDisabled()
                        #if os(iOS)
                            .textInputAutocapitalization(.never)
                        #endif
                    } else {
                        TextField(secondaryCredentialLabel, text: $accountIdentifier)
                            .autocorrectionDisabled()
                        #if os(iOS)
                            .textInputAutocapitalization(.never)
                        #endif
                    }
                }

                if providerID == .claude || providerID == .openai {
                    apiUsageReportingFields
                }
            }
            .padding(.horizontal, 12)
            .listRowBackground(Color.white.opacity(0.04))

            if providerID == .mistral || providerID == .deepseek || providerID == .cerebras
                 || providerID == .meta || providerID == .qwen || providerID == .mimo
                 || providerID == .openrouter {
                billingAnchorSection
             }

            Section("Advanced") {
                if providerID == .claude {
                    Toggle("Read Claude Code's sign-in from the Keychain", isOn: claudeCodeKeychainFallbackEnabled)
                    Text("Reads the token Claude Code already holds so the dashboard can show live 5-hour and weekly meters. Limit Counter reads that Keychain item the way Claude Code itself does, through macOS's `security` tool, so Claude Code's renewals (which reset the item's access grants every few hours) never trigger a Keychain password prompt. Limit Counter only ever reads the item — Claude Code stays the only thing that signs in, renews or writes it. Background refreshes never show the macOS dialog; if one ever appears after you click Refresh, choose Always Allow. The meters go quiet when Claude Code has not run for over 8 hours; running it brings them back.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if providerID == .openai {
                    Text("Grant the full `~/.codex` folder above. The app rereads only `auth.json` inside that persistent sandbox grant, so token rotation and CLI updates do not require another file-level permission prompt.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if providerID == .chatgpt {
                    Text("Use the import button to grant access to `~/Library/Application Support/com.openai.chat`. The app reads local ChatGPT desktop cache activity like recent chats, drafts, and projects.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if providerID == .codexTelemetry {
                    Text("Use the import button to grant access to the full `~/.codex` folder for reliable Codex activity. Selecting only `logs_2.sqlite` works as a limited fallback, but it cannot discover session files.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if providerID == .openaiAPI {
                    Text("Use an OpenAI admin API key plus a project ID. This provider reads official organization usage and costs endpoints only; it does not inspect browser sessions or local app credentials.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    TextField("Custom Endpoint (optional)", text: $customEndpoint)
                        .autocorrectionDisabled()
                    #if os(iOS)
                        .textInputAutocapitalization(.never)
                    #endif
                } else if providerID == .cursor || providerID == .x {
                    Text(providerID == .x
                         ? "Connect your unified Cursor account using the session import above or select its Cursor data folder. The shared allowance appears here; legacy plans stay under Cursor and Grok."
                         : "Use the in-app Cursor session import flow above for live usage meters. You can also import Cursor's `globalStorage` folder or `state.vscdb` for cached account metadata and local AI activity stats.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    TextField("Custom Endpoint (optional)", text: $customEndpoint)
                        .autocorrectionDisabled()
                    #if os(iOS)
                        .textInputAutocapitalization(.never)
                    #endif
                } else if providerID == .gemini {
                    Text("Use the import button to grant access to `~/.gemini`. The app reads local Gemini CLI session history and turns it into token-based usage snapshots.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    Picker("Limit preset", selection: geminiLimitPresetSelection) {
                        ForEach(GeminiLimitPreset.allCases) { preset in
                            Text(preset.title).tag(preset.rawValue)
                        }
                    }
                    .pickerStyle(.menu)
                    Text(selectedGeminiLimitPreset.detail)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if providerID == .grok {
                    Text("Use the import button to grant access to `~/.grok`. Limit Counter runs the local `grok` CLI with `/usage`, parses the weekly quota screen, and keeps TaskWraith data optional for activity enrichment.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if providerID == .antigravity {
                    Text("After granting access, Limit Counter reads the official CLI session and requests Antigravity 5-hour and 7-day quota windows on a looping cadence: 4m → 7m → 16m → 3m → 21m. Manual refresh always fetches immediately. Background refreshes never send model prompts.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if providerID == .mistral {
                    TextField("Vibe data folder", text: $customEndpoint)
                        .autocorrectionDisabled()
                    #if os(iOS)
                        .textInputAutocapitalization(.never)
                    #endif
                    Text(providerID.securityNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if providerID == .meta {
                    Text(providerID.securityNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if providerID == .cerebras {
                    Text(providerID.securityNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if providerID == .kimi {
                    Text("Paste a Kimi Code Console API key above, or import `~/.kimi-code` for the current CLI OAuth session and local activity. Limit Counter renews and safely persists Kimi's rotating OAuth token; an old `~/.kimi` grant must be replaced through the folder picker.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if providerID == .ollama {
                    Text("Paste your `__Secure-session` cookie from ollama.com (found in browser DevTools → Storage/Application → Cookies → ollama.com → `__Secure-session`). Limit Counter securely saves it to macOS Keychain and reads your 5-hour, Weekly, or monthly included-usage budget from ollama.com/settings.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                } else if providerID == .openrouter {
                    Text("Paste your OpenRouter API key (`sk-or-v1-...`) above. Limit Counter securely saves it to macOS Keychain and requests `https://openrouter.ai/api/v1/auth/key` to track live spend and any spending cap on the key. Add your loaded credit or a management key under Billing Anchor for a credit meter.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                    TextField("Custom Endpoint (optional)", text: $customEndpoint)
                        .autocorrectionDisabled()
                    #if os(iOS)
                        .textInputAutocapitalization(.never)
                    #endif
                } else {
                    TextField("Custom Endpoint (optional)", text: $customEndpoint)
                        .autocorrectionDisabled()
                    #if os(iOS)
                        .textInputAutocapitalization(.never)
                    #endif

                    Text(providerID.securityNote)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            .padding(.horizontal, 12)
            .listRowBackground(Color.white.opacity(0.04))

            Section {
                Button(action: saveCredential) {
                    HStack {
                        Spacer()
                        Text(isSaved ? "Saved!" : "Save")
                            .fontWeight(.semibold)
                            .foregroundStyle(isSaved ? .green : accent)
                        Spacer()
                    }
                }

                Button(role: .destructive, action: deleteCredential) {
                    HStack {
                        Spacer()
                        Text("Remove Credentials")
                        Spacer()
                    }
                }
            }
            .padding(.horizontal, 12)
            .listRowBackground(Color.white.opacity(0.04))
        }
        .padding(.horizontal, 6)
        .padding(.vertical, 6)
        .scrollContentBackground(.hidden)
        // The grouped style is the one that actually compresses to the width it
        // is given. The default `.columns` style sizes itself from its widest
        // row and overflows instead, which is what pushed this form out past
        // both edges of the sheet.
        .formStyle(.grouped)
        .navigationTitle(
            accountRegistry.label(for: account).map { "\(providerID.displayName) · \($0)" } ?? providerID.displayName
        )
        .onDisappear(perform: commitAccountLabel)
        #if os(iOS)
        .navigationBarTitleDisplayMode(.inline)
        #endif
        .onAppear(perform: loadExisting)
    }
}
