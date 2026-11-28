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
enum ProviderSetupPolicy {

    // MARK: - Values

}

