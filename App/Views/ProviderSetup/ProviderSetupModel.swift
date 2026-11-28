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
final class ProviderSetupModel: ObservableObject {

    // MARK: Navigation

    @Published var page: ProviderSetupPage = .overview

    /// The provider whose page is showing, if any. Kept separate from `page` so
    /// a full-canvas step (a browser sign-in) can take over without losing the
    /// rail's selection.
    var selectedProviderID: ProviderID? {
        switch page {
        case .provider(let id): return id
        case .credential(let account): return account.providerID
        case .overview, .preferences: return nil
        }
    }

    // MARK: State

    @Published var health: [ProviderID: ProviderSetupHealth] = [:]
    /// Secondary accounts only; the primary account's health is `health`.
    @Published var accountHealth: [ProviderAccountKey: ProviderSetupHealth] = [:]
    @Published var detected: [CredentialImportService.DetectedCredential] = []
    @Published var banner: ProviderSetupBanner?

    /// In-flight edits, hydrated lazily and kept for the sheet's lifetime so
    /// switching pages does not silently discard them.
    @Published var drafts: [ProviderID: ProviderSetupPolicy.Draft] = [:]
    var savedDrafts: [ProviderID: ProviderSetupPolicy.Draft] = [:]

    let store: ProviderCredentialStoring
    let visibility: ProviderVisibilityStore
    let order: ProviderCardOrderStore
    let accounts: ProviderAccountRegistry
    let home: URL
    var bannerDismissal: Task<Void, Never>?
    /// Held for the sheet's lifetime. Recomputing one provider's health must not
    /// silently drop the sync error that made it need attention in the first
    /// place — saving a credential does not prove the next fetch will parse.
    var syncErrors: [ProviderID: String] = [:]

    init(
        store: ProviderCredentialStoring = KeychainService.shared,
        visibility: ProviderVisibilityStore = .shared,
        order: ProviderCardOrderStore = .shared,
        accounts: ProviderAccountRegistry = .shared,
        home: URL = FileManager.default.homeDirectoryForCurrentUser
    ) {
        self.store = store
        self.visibility = visibility
        self.order = order
        self.accounts = accounts
        self.home = home
    }

    // MARK: Sheet lifecycle
















    static let liveBookmarkFactory: (URL) -> Data? = { url in
        do {
            return try url.bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
        } catch {
            print("[ProviderSetupModel] Failed to create bookmark: \(error)")
            return nil
        }
    }
}

#endif
