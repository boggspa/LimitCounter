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
    func importFromFile() {
        #if os(macOS)
        CredentialImportService.showImportPanel(for: providerID, account: account) { result in
            DispatchQueue.main.async {
                switch result {
                case .success(let credential):
                    self.applyImportedCredential(credential)
                case .failure(let error):
                    if let importError = error as? CredentialImportService.ImportError,
                       case .userCancelled = importError {
                        return
                    }
                    if let importError = error as? CredentialImportService.ImportError {
                        self.importError = importError.errorDescription
                    } else {
                        self.importError = error.localizedDescription
                    }
                    self.showImportError = true
                }
            }
        }
        #else
        importError = "File import not supported on this platform."
        showImportError = true
        #endif
    }
    func importDetectedCredential(_ detected: CredentialImportService.DetectedCredential) {
        if detected.providerID == .openai || detected.providerID == .kimi || detected.providerID == .antigravity
            || detected.providerID == .mistral || detected.providerID == .cerebras
            || detected.providerID == .meta {
            // Auto-detection can suggest the path, but only NSOpenPanel can
            // issue a persistent sandbox grant for this folder.
            importFromFile()
            return
        }

        do {
            let credential = try CredentialImportService.importFromURL(detected.fileURL, for: detected.providerID)
            applyImportedCredential(credential)
        } catch {
            importError = (error as? CredentialImportService.ImportError)?.errorDescription
                ?? error.localizedDescription
            showImportError = true
        }
    }
    func importCodexTelemetryFromFile() {
        #if os(macOS)
        CredentialImportService.showImportPanel(for: .codexTelemetry) { result in
            DispatchQueue.main.async {
                switch result {
                case .success(let credential):
                    self.saveCodexTelemetryCredential(credential)
                case .failure(let error):
                    if let importError = error as? CredentialImportService.ImportError {
                        self.importError = importError.errorDescription
                    } else {
                        self.importError = error.localizedDescription
                    }
                    self.showImportError = true
                }
            }
        }
        #else
        importError = "File import not supported on this platform."
        showImportError = true
        #endif
    }
    func importCodexTelemetryCredential(_ detected: CredentialImportService.DetectedCredential) {
        _ = detected
        importCodexTelemetryFromFile()
    }
    func saveCodexTelemetryCredential(_ imported: CredentialImportService.ImportedCredential) {
        var extraFields = imported.extraFields ?? [:]
        if let bookmarkData = imported.bookmarkData {
            extraFields["bookmarkData"] = bookmarkData.base64EncodedString()
        }

        let credential = ProviderCredential(
            accessToken: imported.accessToken,
            accountIdentifier: imported.accountIdentifier,
            customEndpoint: imported.customEndpoint,
            extraFields: extraFields.isEmpty ? nil : extraFields,
            bookmarkData: imported.bookmarkData
        )

        if credential.isEmpty {
            KeychainService.shared.delete(for: .codexTelemetry)
        } else if !KeychainService.shared.save(credential, for: .codexTelemetry) {
            showKeychainSaveFailure(for: .codexTelemetry)
            return
        }

        loadCodexTelemetryCredential()
        loadedBillingAnchorSignature = ProviderSetupPolicy.billingAnchorSignature(
            currentDraft,
            providerID: providerID
        )
        codexTelemetrySaved = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { codexTelemetrySaved = false }
    }
    func deleteCodexTelemetryCredential() {
        KeychainService.shared.delete(for: .codexTelemetry)
        loadCodexTelemetryCredential()
        codexTelemetrySaved = false
    }
    func loadCodexTelemetryCredential() {
        guard providerID == .openai else { return }

        if let credential = KeychainService.shared.credential(for: .codexTelemetry) {
            codexTelemetryEndpoint = credential.customEndpoint ?? ""
            codexTelemetryHasCredential = true
        } else {
            codexTelemetryEndpoint = ""
            codexTelemetryHasCredential = false
        }
    }
    /// The form's editable state as a value, so the shared policy can act on it.
    var currentDraft: ProviderSetupPolicy.Draft {
        ProviderSetupPolicy.Draft(
            accessToken: accessToken,
            accountIdentifier: accountIdentifier,
            customEndpoint: customEndpoint,
            extraFields: storedExtraFields,
            loadedBillingAnchorSignature: loadedBillingAnchorSignature
        )
    }
    func apply(_ draft: ProviderSetupPolicy.Draft) {
        accessToken = draft.accessToken
        accountIdentifier = draft.accountIdentifier
        customEndpoint = draft.customEndpoint
        storedExtraFields = draft.extraFields
        loadedBillingAnchorSignature = draft.loadedBillingAnchorSignature
    }
    func applySessionFlags(from draft: ProviderSetupPolicy.Draft) {
        let flags = ProviderSetupPolicy.sessionFlags(draft, providerID: providerID)
        cursorSessionImported = flags.cursor
        kimiWebSessionImported = flags.kimiWeb
        ollamaSessionImported = flags.ollama
        mistralSessionImported = flags.mistral
        metaWebSessionImported = flags.metaWeb
        cerebrasWebSessionImported = flags.cerebras
        qwenWebSessionImported = flags.qwen
        mimoWebSessionImported = flags.mimo
        museSubscriptionImported = flags.museSubscription
        museCliGranted = flags.museCli
    }
    func loadExisting() {
        let credential = KeychainService.shared.credential(for: account)
        let draft = ProviderSetupPolicy.draft(from: credential, providerID: providerID)
        apply(draft)
        applySessionFlags(from: draft)
        accountLabelDraft = accountRegistry.label(for: account) ?? ""

        // A second Claude account exists for its live meters, and those come
        // from that account's own Claude Code sign-in, so the read starts on.
        // The primary keeps its explicit opt-in.
        if !account.isPrimary, providerID == .claude, credential == nil {
            ClaudeOAuthCredentialPolicy.setClaudeCodeKeychainFallbackEnabled(true, in: &storedExtraFields)
        }

        // Scan for available credential files
        detectedCredentials = CredentialImportService.detectAvailableCredentials()
        print("[SettingsView] Loaded \(detectedCredentials.count) credentials for \(providerID)")
        for cred in detectedCredentials {
            print("  - \(cred.providerID): \(cred.fileURL.path)")
        }

        loadCodexTelemetryCredential()
    }
    func saveCredential() {
        _ = persistDraft(extraFieldsOverride: nil)
    }
    /// The single save path. `extraFieldsOverride` is how an import writes a
    /// freshly merged field set instead of whatever the form currently holds.
    func persistDraft(extraFieldsOverride: [String: String]?) -> Bool {
        let draft = currentDraft
        var input = ProviderSetupPolicy.saveInput(
            for: draft,
            providerID: providerID,
            now: Date(),
            suppliedExtraFields: extraFieldsOverride
        )

        // Creating the bookmark is I/O and stays here, inside whatever grant the
        // user has just handed over.
        if let bookmarkURL = input.bookmarkSourceURL {
            #if os(macOS)
            do {
                let bookmarkData = try bookmarkURL.bookmarkData(
                    options: .withSecurityScope,
                    includingResourceValuesForKeys: nil,
                    relativeTo: nil
                )
                input.extraFields["bookmarkData"] = bookmarkData.base64EncodedString()
                print("[SettingsView] Created security-scoped folder-grant bookmark for \(providerID.rawValue)")
            } catch {
                print("[SettingsView] Failed to create bookmark: \(error)")
            }
            #endif
        }

        let credential = ProviderSetupPolicy.credential(
            from: draft,
            providerID: providerID,
            extraFields: input.extraFields
        )
        if credential.isEmpty {
            deleteCredential()
            return true
        }

        guard KeychainService.shared.save(credential, for: account) else {
            showKeychainSaveFailure(for: providerID)
            return false
        }

        storedExtraFields = input.extraFields
        var saved = draft
        saved.extraFields = input.extraFields
        loadedBillingAnchorSignature = ProviderSetupPolicy.billingAnchorSignature(
            saved,
            providerID: providerID
        )
        applySessionFlags(from: saved)
        isSaved = true
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) { isSaved = false }
        return true
    }
    @discardableResult
    /// Grants the sandboxed app permission to run the Muse launcher. The
    /// bookmark must cover the containing folder, not just the launcher: the
    /// `muse` script execs the versioned `muse-bin-*` binary beside it.
    func grantMuseCliAccess() {
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.title = "Grant access to the Muse CLI"
        panel.message = "Select the folder containing the `muse` launcher (usually ~/.local/bin) so Limit Counter can read your subscription meters locally."
        panel.prompt = "Grant"
        // Folders only. The `muse` script execs the versioned `muse-bin-*`
        // binary beside it, so a file-scoped bookmark could not run it — and
        // allowing files lets a stray selection be granted instead of the
        // folder the user is browsing.
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true

        let defaultURL = MuseCliBinaryLocator.defaultBinaryURL().deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: defaultURL.path) {
            panel.directoryURL = defaultURL
        }

        // `begin`, never `runModal`: this view is hosted inside a sheet, and a
        // nested modal run loop there freezes SwiftUI layout and strands the
        // Powerbox panel behind the app. The security-scope dance stays inside
        // the completion handler so validation runs within the grant the panel
        // has just handed over.
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            // The panel returns the folder itself; a file only arrives if the
            // user dragged one in, in which case its folder is what we need.
            let folderURL = url.hasDirectoryPath ? url : url.deletingLastPathComponent()
            let didStartScope = folderURL.startAccessingSecurityScopedResource()
            defer { if didStartScope { folderURL.stopAccessingSecurityScopedResource() } }
            guard MuseCliBinaryLocator.binaryURL(within: folderURL) != nil else {
                importError = "No `muse` launcher was found in \(folderURL.lastPathComponent). Open the folder that contains the `muse` command (usually ~/.local/bin) and click Grant without selecting a file."
                showImportError = true
                return
            }
            guard let bookmarkData = try? folderURL.bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            ) else {
                importError = "Could not create a security-scoped bookmark for that folder."
                showImportError = true
                return
            }

            var extraFields = storedExtraFields
            extraFields[SpendProviderCredentialField.museCliBookmark] = bookmarkData.base64EncodedString()
            guard saveCredentialWithExtraFields(extraFields) else { return }
            museCliGranted = true
            verifyMuseCliGrant(fields: extraFields)
        }
        #endif
    }
    /// Runs the probe straight after granting so the result is visible now
    /// rather than at the next ten-minute refresh — and so a sandbox or
    /// sign-in problem is reported instead of silently falling back.
    func verifyMuseCliGrant(fields: [String: String]) {
        #if os(macOS)
        isProbingMuseCli = true
        museCliProbeStatus = "Reading subscription meters from the Muse CLI…"
        Task {
            let reading = await MetaProviderClient.probeMuseCli(
                fields: fields,
                now: Date(),
                userInitiated: true
            )
            await MainActor.run {
                isProbingMuseCli = false
                guard let reading else {
                    museCliProbeStatus = "The CLI ran but reported no meters. Check that `muse` starts in Terminal and is signed in, then try again."
                    return
                }
                let current = reading.currentUsedPercent.map { "\(Int($0.rounded()))%" } ?? "—"
                let weekly = reading.weeklyUsedPercent.map { "\(Int($0.rounded()))%" } ?? "—"
                let plan = reading.planName ?? "Muse Code"
                museCliProbeStatus = "\(plan): current \(current), weekly \(weekly)"
            }
        }
        #endif
    }
    func saveCredentialWithExtraFields(
        _ suppliedExtraFields: [String: String]
    ) -> Bool {
        persistDraft(extraFieldsOverride: suppliedExtraFields)
    }
    @discardableResult
    func applyImportedCredential(
        _ credential: CredentialImportService.ImportedCredential
    ) -> Bool {
        var merged = (providerID == .cursor || providerID == .x)
            ? ProviderSetupPolicy.mergingCursor(
                currentDraft,
                imported: credential,
                existing: KeychainService.shared.credential(for: account)
            )
            : ProviderSetupPolicy.merging(
                currentDraft,
                imported: credential,
                providerID: providerID
            )
        // The folder grant is what makes a second Claude account readable at
        // all; an import that cleared the opt-in would leave it meterless.
        if providerID == .claude, !account.isPrimary {
            ClaudeOAuthCredentialPolicy.setClaudeCodeKeychainFallbackEnabled(true, in: &merged.extraFields)
        }
        // A new session may be a different Mistral account, whose meters the
        // previous session's last reading must not stand in for.
        if providerID == .mistral {
            MistralWebReadingCache.clear(for: account)
        }
        apply(merged)
        return saveCredentialWithExtraFields(merged.extraFields)
    }
    func commitAccountLabel() {
        guard !account.isPrimary else { return }
        accountRegistry.rename(account, to: accountLabelDraft)
        accountLabelDraft = accountRegistry.label(for: account) ?? accountLabelDraft
    }
    func showKeychainSaveFailure(for targetProviderID: ProviderID) {
        isSaved = false
        importError = "Limit Counter could not save \(targetProviderID.displayName) credentials to Keychain. Unlock the login keychain, check the permission prompt, and try again."
        showImportError = true
    }
    func deleteCredential() {
        if providerID == .cursor {
            CursorSessionImportModel.clearStoredWebsiteData()
        } else if providerID == .qwen {
            QwenWebSessionImportModel.clearStoredWebsiteData()
        } else if providerID == .mimo {
            MimoWebSessionImportModel.clearStoredWebsiteData()
        } else if providerID == .mistral {
            MistralWebReadingCache.clear(for: account)
        }
        KeychainService.shared.delete(for: account)
        accessToken = ""
        accountIdentifier = ""
        customEndpoint = ""
        cursorSessionImported = false
        kimiWebSessionImported = false
        qwenWebSessionImported = false
        mimoWebSessionImported = false
        storedExtraFields = [:]
        loadedBillingAnchorSignature = ""
    }
}
