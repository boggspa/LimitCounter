import Combine
import Foundation

#if os(macOS)




/// One sheet session's state, owned by the dashboard and shared by every page.
///
/// This exists so the per-provider pages hold no credential state of their own.
/// The old design gave each provider window its own copy of 25 `@State`
/// variables, re-read the Keychain on every open, and re-walked the filesystem
/// on every render pass of every row.

// MARK: - ProviderSetupModel (extension)

extension ProviderSetupModel {
    /// Disabled providers are absent from setup entirely — a greyed row is
    /// still a row you have to skip past.
    var enabledProviderIDs: [ProviderID] {
        visibility.allVisibleProviderIDs
    }
    var disabledProviderIDs: [ProviderID] {
        let enabled = Set(enabledProviderIDs)
        return ProviderID.userFacingCases.filter { !enabled.contains($0) }
    }
    func health(for providerID: ProviderID) -> ProviderSetupHealth {
        health[providerID] ?? .notSetUp
    }
    /// Attention first — the thing that just broke is what they came for.
    var attentionProviderIDs: [ProviderID] {
        dashboardOrdered(enabledProviderIDs.filter { health(for: $0).isAttention })
    }
    /// Mirrors the dashboard order the user already arranged, so the rail needs
    /// no second mental model.
    var connectedProviderIDs: [ProviderID] {
        dashboardOrdered(
            enabledProviderIDs.filter { health(for: $0).isConnected && !health(for: $0).isAttention }
        )
    }
    var notSetUpProviderIDs: [ProviderID] {
        dashboardOrdered(enabledProviderIDs.filter { health(for: $0) == .notSetUp })
    }
    func dashboardOrdered(_ providerIDs: [ProviderID]) -> [ProviderID] {
        providerIDs.sorted { order.rank(for: $0) < order.rank(for: $1) }
    }
    func enable(_ providerID: ProviderID) {
        visibility.setVisible(providerID, true)
        refreshHealth(for: providerID)
        page = .provider(providerID)
    }
}

#endif
