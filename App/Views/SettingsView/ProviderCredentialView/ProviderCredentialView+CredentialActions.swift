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
    func saveCredentialWithExtraFields(
        _ suppliedExtraFields: [String: String]
    ) -> Bool {
        persistDraft(extraFieldsOverride: suppliedExtraFields)
    }
    @discardableResult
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
