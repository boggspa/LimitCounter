import Combine
import Foundation

#if os(macOS)




/// One sheet session's state, owned by the dashboard and shared by every page.
///
/// This exists so the per-provider pages hold no credential state of their own.
/// The old design gave each provider window its own copy of 25 `@State`
/// variables, re-read the Keychain on every open, and re-walked the filesystem
/// on every render pass of every row.
@MainActor
extension ProviderSetupModel {

    func save(
        _ providerID: ProviderID,
        extraFieldsOverride: [String: String]? = nil,
        now: Date = Date(),
        bookmarkFactory: (URL) -> Data? = ProviderSetupModel.liveBookmarkFactory
    ) -> Bool {
        let draft = draft(for: providerID)
        var input = ProviderSetupPolicy.saveInput(
            for: draft,
            providerID: providerID,
            now: now,
            suppliedExtraFields: extraFieldsOverride
        )

        if let bookmarkURL = input.bookmarkSourceURL, let data = bookmarkFactory(bookmarkURL) {
            input.extraFields["bookmarkData"] = data.base64EncodedString()
        }

        let credential = ProviderSetupPolicy.credential(
            from: draft,
            providerID: providerID,
            extraFields: input.extraFields
        )
        if credential.isEmpty {
            delete(providerID)
            return true
        }

        guard store.save(credential, for: providerID) else {
            show(
                .error(
                    providerID: providerID,
                    message: "Limit Counter could not save \(providerID.displayName) credentials to Keychain. Unlock the login keychain, check the permission prompt, and try again."
                )
            )
            return false
        }

        var saved = draft
        saved.extraFields = input.extraFields
        saved.loadedBillingAnchorSignature = ProviderSetupPolicy.billingAnchorSignature(
            saved,
            providerID: providerID
        )
        drafts[providerID] = saved
        savedDrafts[providerID] = saved
        // The user has supplied a new credential, so the previous failure no
        // longer describes the current setup. The next sync re-adds it if the
        // provider is still unhappy.
        clearSyncError(for: providerID)
        refreshHealth(for: providerID)
        show(.saved(providerID))
        return true
    }
    func delete(_ providerID: ProviderID) {
        clearStoredWebsiteData(for: providerID)
        store.delete(for: providerID)
        let empty = ProviderSetupPolicy.Draft()
        drafts[providerID] = empty
        savedDrafts[providerID] = empty
        clearSyncError(for: providerID)
        refreshHealth(for: providerID)
    }
    /// Takes the provider out of Limit Counter entirely: every extra account,
    /// the primary credential and browser session, then its place on the
    /// dashboard and in the rail. Deleting the credential alone left the
    /// provider enabled — and a provider with a readable local source (or a
    /// sync error) looked exactly as it did before, so "Remove" appeared to do
    /// nothing. It can be added back from "Add provider".
    func removeProvider(_ providerID: ProviderID) {
        for record in accounts.accounts(for: providerID) {
            removeAccount(record.key)
        }
        delete(providerID)
        disable(providerID)
    }
    /// Only these three clear their browser session on delete today. The
    /// asymmetry with kimi/ollama/mistral/meta/cerebras predates this refactor
    /// and is preserved deliberately rather than widened here.
    func clearStoredWebsiteData(for providerID: ProviderID) {
        switch providerID {
        case .cursor: CursorSessionImportModel.clearStoredWebsiteData()
        case .qwen: QwenWebSessionImportModel.clearStoredWebsiteData()
        case .mimo: MimoWebSessionImportModel.clearStoredWebsiteData()
        default: break
        }
    }
    func applyImport(
        _ imported: CredentialImportService.ImportedCredential,
        for providerID: ProviderID
    ) -> Bool {
        let merged = (providerID == .cursor || providerID == .x)
            ? ProviderSetupPolicy.mergingCursor(
                draft(for: providerID),
                imported: imported,
                existing: store.credential(for: providerID)
            )
            : ProviderSetupPolicy.merging(
                draft(for: providerID),
                imported: imported,
                providerID: providerID
            )
        drafts[providerID] = merged
        let didSave = save(providerID, extraFieldsOverride: merged.extraFields)
        if didSave { rescanDetectedCredentials() }
        return didSave
    }

    // MARK: Banner
    func addAccount(for providerID: ProviderID, label: String) -> ProviderAccountKey? {
        guard let record = accounts.addAccount(for: providerID, label: label) else { return nil }
        accountHealth[record.key] = .notSetUp
        page = .credential(record.key)
        return record.key
    }
    /// Removes the account's credential, its cached readings and its roster
    /// entry, in that order, so a crash midway leaves a labelled account with
    /// no secret rather than an orphaned secret. Its own browser sign-in
    /// store, if it had one, goes with it.
    func removeAccount(_ key: ProviderAccountKey) {
        store.delete(for: key)
        QuotaSnapshotStore.shared.clear(account: key)
        if key.providerID == .mistral {
            MistralWebReadingCache.clear(for: key)
            MistralAnchorWatermarkStore.clear(for: key)
        }
        Task { await ProviderWebSessionStore.removeStore(for: key) }
        accounts.remove(key)
        accountHealth.removeValue(forKey: key)
        if case .credential(let current) = page, current == key {
            page = .provider(key.providerID)
        }
        refreshHealth(for: key.providerID)
    }
    /// Re-scans for local credential files. Only worth doing after an import,
    /// not on every page change.
    func rescanDetectedCredentials() {
        detected = CredentialImportService.detectAvailableCredentials()
    }

    // MARK: Rail contents

    // MARK: Enabling and disabling
}

#endif
