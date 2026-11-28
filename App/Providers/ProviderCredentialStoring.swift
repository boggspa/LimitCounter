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

// MARK: - ProviderCredentialStoring

/// The Keychain surface provider setup needs, so tests can substitute a fake
/// rather than writing to the real login keychain.
protocol ProviderCredentialStoring {
    func credential(for providerID: ProviderID) -> ProviderCredential?
    func hasCredential(for providerID: ProviderID) -> Bool
    @discardableResult
    func save(_ credential: ProviderCredential, for providerID: ProviderID) -> Bool
    func delete(for providerID: ProviderID)

    /// Account-keyed variants. The primary account of a provider is the
    /// provider-keyed item above; only secondary accounts need a store that
    /// knows about slots.
    func credential(for account: ProviderAccountKey) -> ProviderCredential?
    func hasCredential(for account: ProviderAccountKey) -> Bool
    @discardableResult
    func save(_ credential: ProviderCredential, for account: ProviderAccountKey) -> Bool
    func delete(for account: ProviderAccountKey)
}


// MARK: - ProviderCredentialStoring

/// A store that only knows providers behaves as if it held no secondary
/// accounts, which keeps older fakes and single-account callers correct.
extension ProviderCredentialStoring {
    func credential(for account: ProviderAccountKey) -> ProviderCredential? {
        account.isPrimary ? credential(for: account.providerID) : nil
    }

    func hasCredential(for account: ProviderAccountKey) -> Bool {
        account.isPrimary ? hasCredential(for: account.providerID) : false
    }

    @discardableResult
    func save(_ credential: ProviderCredential, for account: ProviderAccountKey) -> Bool {
        account.isPrimary ? save(credential, for: account.providerID) : false
    }

    func delete(for account: ProviderAccountKey) {
        if account.isPrimary { delete(for: account.providerID) }
    }
}


// MARK: - KeychainService

extension KeychainService: ProviderCredentialStoring {}

