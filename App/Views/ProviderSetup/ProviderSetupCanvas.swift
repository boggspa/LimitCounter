import SwiftUI

#if os(macOS)

/// The right-hand pane: one decision at a time, centred, with generous air.
/// It never shows a form dump — anything dense lives behind `Advanced`.
struct ProviderSetupCanvas: View {
    @ObservedObject var model: ProviderSetupModel
    var onRefresh: () -> Void
    var lastSyncDate: Date?

    var body: some View {
        ZStack {
            switch model.page {
            case .overview:
                ProviderSetupOverviewPage(
                    model: model,
                    onRefresh: onRefresh,
                    lastSyncDate: lastSyncDate
                )
            case .provider(let providerID):
                ProviderSetupProviderPage(
                    model: model,
                    providerID: providerID,
                    onConfigure: { model.page = .credential(.primary(providerID)) }
                )
                // A stable identity per provider, so switching pages does not
                // re-run onAppear work against the wrong provider.
                .id(providerID)
            case .credential(let account):
                // The existing configuration form, hosted as a page. It used to
                // get an `NSWindow` of its own, one per provider, pinned above
                // every other app.
                ProviderCredentialView(account: account)
                    .id(account)
                    .onDisappear { model.refreshHealth(for: account.providerID) }
            case .preferences:
                ProviderSetupPreferencesPage(model: model)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .animation(.easeInOut(duration: 0.16), value: model.page)
    }
}

// MARK: - Overview


// MARK: - Provider page



// MARK: - Preferences


#endif
