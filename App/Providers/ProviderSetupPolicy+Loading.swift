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
    /// Builds a form draft from the stored credential.
    static func draft(from credential: ProviderCredential?, providerID: ProviderID) -> Draft {
        guard let cred = credential else { return Draft() }

        var draft = Draft()
        if providerID == .claude {
            // Claude stores the two values swapped relative to every other
            // provider: the token lives in `customEndpoint` and the account in
            // `accessToken`. `credential(from:)` inverts it back on save. Do not
            // "fix" this — it would invalidate every existing Claude credential.
            draft.accessToken = cred.customEndpoint ?? ""
            draft.accountIdentifier = cred.accessToken ?? ""
        } else {
            draft.accessToken = cred.accessToken ?? ""
        }
        // Intentionally overwrites the Claude branch's `accountIdentifier` above,
        // which is therefore dead for Claude. Preserved as-is: the assignment
        // order is what existing credentials were written against.
        draft.accountIdentifier = cred.accountIdentifier ?? ""
        draft.extraFields = cred.extraFields ?? [:]

        if providerID == .devin, let restoredEndpoint = restoredDevinEndpoint(from: cred) {
            draft.customEndpoint = restoredEndpoint
        } else {
            draft.customEndpoint = cred.customEndpoint ?? ""
        }

        draft.loadedBillingAnchorSignature = billingAnchorSignature(draft, providerID: providerID)
        return draft
    }
}

extension ProviderSetupPolicy {
    /// Devin's endpoint is displayed from its bookmark when one resolves, so the
    /// form shows the folder the user actually granted.
    static func restoredDevinEndpoint(from credential: ProviderCredential) -> String? {
        guard let bookmarkBase64 = credential.extraFields?["bookmarkData"],
              let bookmarkData = Data(base64Encoded: bookmarkBase64) else {
            return nil
        }

        var isStale = false
        do {
            #if os(macOS)
            let options: URL.BookmarkResolutionOptions = .withSecurityScope
            #else
            let options: URL.BookmarkResolutionOptions = []
            #endif
            let resolvedURL = try URL(
                resolvingBookmarkData: bookmarkData,
                options: options,
                bookmarkDataIsStale: &isStale
            )
            if resolvedURL.hasDirectoryPath, let customEndpoint = credential.customEndpoint {
                return customEndpoint
            }
            return resolvedURL.path
        } catch {
            print("[ProviderSetupPolicy] Failed to restore Devin bookmark: \(error)")
            return credential.customEndpoint
        }
    }
}
