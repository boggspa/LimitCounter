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
    /// The editable state of one provider's setup form.
    struct Draft: Equatable {
        var accessToken: String = ""
        var accountIdentifier: String = ""
        var customEndpoint: String = ""
        var extraFields: [String: String] = [:]
        /// The billing-anchor signature as loaded from the store. `anchorUpdatedAt`
        /// is stamped only when the current signature differs from this.
        var loadedBillingAnchorSignature: String = ""

        init(
            accessToken: String = "",
            accountIdentifier: String = "",
            customEndpoint: String = "",
            extraFields: [String: String] = [:],
            loadedBillingAnchorSignature: String = ""
        ) {
            self.accessToken = accessToken
            self.accountIdentifier = accountIdentifier
            self.customEndpoint = customEndpoint
            self.extraFields = extraFields
            self.loadedBillingAnchorSignature = loadedBillingAnchorSignature
        }
    }
}

extension ProviderSetupPolicy {
    /// Which "already imported" affordances a provider page should show as done.
    struct SessionFlags: Equatable {
        var cursor = false
        var kimiWeb = false
        var ollama = false
        var mistral = false
        var metaWeb = false
        var cerebras = false
        var qwen = false
        var mimo = false
        var museSubscription = false
        var museCli = false
    }
    enum Status: Equatable {
        /// A credential is stored for this provider.
        case configured
        /// No credential, but a local source exists that the app can read unaided.
        case autoDiscoverable
        case needsSetup
    }
    /// The per-provider strings for the import section.
    struct ImportCopy: Equatable {
        let sectionTitle: String
        let buttonTitle: String
        let helpText: String
    }
    /// The half of a save that must happen before the credential is built.
    struct SaveInput: Equatable {
        /// Extra fields with `anchorUpdatedAt` stamped if the anchor moved.
        var extraFields: [String: String]
        /// The folder whose security-scoped bookmark belongs in
        /// `extraFields["bookmarkData"]`, or nil when this provider takes no
        /// folder grant. Creating the bookmark is the caller's job — it is I/O
        /// and it must run while the caller holds the Powerbox grant.
        var bookmarkSourceURL: URL?
    }
    /// Filesystem probes, injected so this stays testable without a real home
    /// directory.
    struct FileProbes {
        var fileExists: (String) -> Bool
        var isReadableFile: (String) -> Bool
        var contentsOfDirectory: (URL) -> [URL]?

        static let live = FileProbes(
            fileExists: { FileManager.default.fileExists(atPath: $0) },
            isReadableFile: { FileManager.default.isReadableFile(atPath: $0) },
            contentsOfDirectory: { url in
                try? FileManager.default.contentsOfDirectory(
                    at: url,
                    includingPropertiesForKeys: nil,
                    options: [.skipsHiddenFiles]
                )
            }
        )
    }
}
