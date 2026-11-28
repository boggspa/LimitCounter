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

    /// Called once when the sheet opens. Everything expensive happens here
    /// rather than per render.
    func load(syncErrors: [ProviderID: String] = [:]) {
        // Always open on Overview: the model outlives a single sheet session, so
        // without this the sheet reopens on whatever page was last visited.
        page = .overview
        clearBanner()
        self.syncErrors = syncErrors
        detected = CredentialImportService.detectAvailableCredentials()
        var computed: [ProviderID: ProviderSetupHealth] = [:]
        var computedAccounts: [ProviderAccountKey: ProviderSetupHealth] = [:]
        for providerID in enabledProviderIDs {
            computed[providerID] = resolvedHealth(for: providerID)
            for record in accounts.accounts(for: providerID) {
                computedAccounts[record.key] = resolvedAccountHealth(for: record.key)
            }
        }
        health = computed
        accountHealth = computedAccounts
    }
    /// Recomputes one provider, and every account under it, after a save,
    /// delete or import.
    func refreshHealth(for providerID: ProviderID) {
        health[providerID] = resolvedHealth(for: providerID)
        for record in accounts.accounts(for: providerID) {
            accountHealth[record.key] = resolvedAccountHealth(for: record.key)
        }
    }

    // MARK: Additional accounts

    /// Registers the account and opens its form: an account with nothing
    /// behind it yet is not worth a row of its own until it has been set up.
    @discardableResult
    /// The auto-dismiss lives on the model rather than the view, so closing a
    /// page inside the 2s window cannot strand it — and so a "Saved" badge
    /// cannot reappear over a different provider.
    func show(_ banner: ProviderSetupBanner) {
        bannerDismissal?.cancel()
        self.banner = banner
        guard case .saved = banner else { return }
        bannerDismissal = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 2_000_000_000)
            guard !Task.isCancelled else { return }
            self?.banner = nil
        }
    }
    func clearBanner() {
        bannerDismissal?.cancel()
        bannerDismissal = nil
        banner = nil
    }
}

#endif
