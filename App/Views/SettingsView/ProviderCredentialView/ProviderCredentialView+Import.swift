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
            || detected.providerID == .meta || detected.providerID == .devin {
            // Auto-detection can suggest the path, but only NSOpenPanel can
            // issue a persistent sandbox grant for this folder. Devin's
            // state.vscdb is outside the container too: importing it directly
            // saved a path the sandbox could never open, so the card stayed
            // "No usage data yet".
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
}
