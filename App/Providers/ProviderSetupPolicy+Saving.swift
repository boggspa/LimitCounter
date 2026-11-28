import Foundation

/// The value logic behind provider setup, lifted out of `ProviderCredentialView`
/// so it has exactly one implementation and can be tested.
///
/// Everything here is pure: no SwiftUI, no AppKit, no Keychain, and no ambient
/// filesystem access. The two genuinely I/O-shaped steps — resolving a
/// security-scoped bookmark and probing for auto-discoverable credentials —
/// either stay with the caller (`bookmarkSourceURL` names the folder to
/// bookmark, the caller creates it) or take injected probes.
///
/// Bodies were copied across verbatim, quirks included. Where a quirk looks like
/// a bug it is called out in a comment rather than tidied: several of them are
/// load-bearing for existing users' stored credentials.

// MARK: - ProviderSetupPolicy (extension)

extension ProviderSetupPolicy {
    /// The endpoint a credential is written with. Claude's token doubles as its
    /// endpoint (see `draft(from:)`).
    static func resolvedCustomEndpoint(_ draft: Draft, providerID: ProviderID) -> String? {
        providerID == .claude
            ? (draft.accessToken.isEmpty ? nil : draft.accessToken)
            : (draft.customEndpoint.isEmpty ? nil : draft.customEndpoint)
    }
}

extension ProviderSetupPolicy {
    /// Stamps `anchorUpdatedAt` when the billing anchor moved and names the
    /// folder the caller should bookmark.
    ///
    /// - Parameter suppliedExtraFields: overrides the draft's own fields, which
    ///   is how the import path saves a freshly merged set.
    static func saveInput(
        for draft: Draft,
        providerID: ProviderID,
        now: Date,
        suppliedExtraFields: [String: String]? = nil
    ) -> SaveInput {
        var extraFields = suppliedExtraFields ?? draft.extraFields
        if billingAnchorSignature(draft, providerID: providerID) != draft.loadedBillingAnchorSignature {
            extraFields[SpendProviderCredentialField.anchorUpdatedAt] = ISO8601DateFormatter().string(from: now)
        }

        var bookmarkSourceURL: URL?
        if let path = resolvedCustomEndpoint(draft, providerID: providerID),
           localFolderProviders.contains(providerID) {
            let url = URL(fileURLWithPath: path)
            if url.isFileURL {
                // Folder grant: bookmark the directory, not the file inside it.
                bookmarkSourceURL = url.hasDirectoryPath ? url : url.deletingLastPathComponent()
            }
        }

        return SaveInput(extraFields: extraFields, bookmarkSourceURL: bookmarkSourceURL)
    }
    /// Builds the credential to persist. `extraFields` comes from `saveInput`,
    /// with any freshly created bookmark already folded in.
    ///
    /// Note this never populates `ProviderCredential.bookmarkData` — the bookmark
    /// travels in `extraFields["bookmarkData"]`. The Codex telemetry save path is
    /// the sole exception and sets both; it is kept separate for that reason.
    static func credential(
        from draft: Draft,
        providerID: ProviderID,
        extraFields: [String: String]
    ) -> ProviderCredential {
        ProviderCredential(
            accessToken: providerID == .claude
                ? (draft.accountIdentifier.isEmpty ? nil : draft.accountIdentifier)
                : (draft.accessToken.isEmpty ? nil : draft.accessToken),
            accountIdentifier: draft.accountIdentifier.isEmpty ? nil : draft.accountIdentifier,
            customEndpoint: resolvedCustomEndpoint(draft, providerID: providerID),
            extraFields: extraFields.isEmpty ? nil : extraFields
        )
    }
    /// Folds an imported credential into the draft. Providers outside
    /// `fieldPreservingProviders` are reset by an import that omits a field.
    static func merging(
        _ draft: Draft,
        imported: CredentialImportService.ImportedCredential,
        providerID: ProviderID
    ) -> Draft {
        let isKimiWebSessionImport = providerID == .kimi
            && imported.extraFields?["kimiWebAccessToken"]?.isEmpty == false
        let preservesExistingFields = isKimiWebSessionImport
            || fieldPreservingProviders.contains(providerID)

        var merged = draft
        merged.accessToken = imported.accessToken ?? (preservesExistingFields ? draft.accessToken : "")
        merged.accountIdentifier = imported.accountIdentifier ?? (preservesExistingFields ? draft.accountIdentifier : "")
        merged.customEndpoint = imported.customEndpoint ?? (preservesExistingFields ? draft.customEndpoint : "")

        var extraFields = preservesExistingFields ? draft.extraFields : [:]
        for (key, value) in imported.extraFields ?? [:] {
            extraFields[key] = value
        }
        // The Gemini limit preset is a user choice, not a credential; an import
        // must not silently reset it.
        if providerID == .gemini,
           let preservedPreset = draft.extraFields[GeminiLimitPreset.storageKey] {
            extraFields[GeminiLimitPreset.storageKey] = preservedPreset
        }

        if let bookmarkData = imported.bookmarkData {
            let bookmarkBase64 = bookmarkData.base64EncodedString()
            print("[ProviderSetupPolicy] Got bookmark data (length: \(bookmarkData.count), base64 length: \(bookmarkBase64.count))")
            extraFields["bookmarkData"] = bookmarkBase64
        }
        merged.extraFields = extraFields
        return merged
    }
    /// Cursor falls back to the stored credential per field, then derives which
    /// of its two auth modes the result represents.
    static func mergingCursor(
        _ draft: Draft,
        imported: CredentialImportService.ImportedCredential,
        existing: ProviderCredential?
    ) -> Draft {
        let resolvedAccessToken = imported.accessToken
            ?? (draft.accessToken.isEmpty ? existing?.accessToken : draft.accessToken)
        let resolvedAccountIdentifier = imported.accountIdentifier
            ?? (draft.accountIdentifier.isEmpty ? existing?.accountIdentifier : draft.accountIdentifier)
        let resolvedCustomEndpoint = imported.customEndpoint
            ?? (draft.customEndpoint.isEmpty ? existing?.customEndpoint : draft.customEndpoint)

        var merged = draft
        merged.accessToken = resolvedAccessToken ?? ""
        merged.accountIdentifier = resolvedAccountIdentifier ?? ""
        merged.customEndpoint = resolvedCustomEndpoint ?? ""

        var extraFields = existing?.extraFields ?? draft.extraFields
        for (key, value) in imported.extraFields ?? [:] {
            extraFields[key] = value
        }
        if let bookmarkData = imported.bookmarkData {
            let bookmarkBase64 = bookmarkData.base64EncodedString()
            print("[ProviderSetupPolicy] Got Cursor bookmark data (length: \(bookmarkData.count), base64 length: \(bookmarkBase64.count))")
            extraFields["bookmarkData"] = bookmarkBase64
        }

        let hasCookie = extraFields["cursorCookieHeader"]?
            .trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        let hasLocalState = !(merged.customEndpoint.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
            || extraFields["bookmarkData"]?.isEmpty == false
        if hasCookie {
            extraFields["cursorAuthMode"] = "cookie"
        } else if hasLocalState {
            extraFields["cursorAuthMode"] = "localState"
        }

        merged.extraFields = extraFields
        return merged
    }
}
