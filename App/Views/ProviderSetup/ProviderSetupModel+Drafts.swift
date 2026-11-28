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

    /// Hydrated on first use and then kept, so moving between pages preserves
    /// unsaved edits.
    func draft(for providerID: ProviderID) -> ProviderSetupPolicy.Draft {
        if let existing = drafts[providerID] { return existing }
        let fresh = ProviderSetupPolicy.draft(
            from: store.credential(for: providerID),
            providerID: providerID
        )
        drafts[providerID] = fresh
        savedDrafts[providerID] = fresh
        return fresh
    }
    func updateDraft(for providerID: ProviderID, _ mutate: (inout ProviderSetupPolicy.Draft) -> Void) {
        var draft = draft(for: providerID)
        mutate(&draft)
        drafts[providerID] = draft
    }
    func isDirty(_ providerID: ProviderID) -> Bool {
        guard let current = drafts[providerID] else { return false }
        return current != savedDrafts[providerID]
    }
    var hasUnsavedEdits: Bool {
        drafts.keys.contains { isDirty($0) }
    }

    // MARK: Persisting

    /// The one save path. `bookmarkFactory` performs the security-scoped
    /// bookmark; it is injected so the model stays testable and so the real one
    /// runs while the caller still holds the Powerbox grant.
    @discardableResult
    func disable(_ providerID: ProviderID) {
        visibility.setVisible(providerID, false)
        health.removeValue(forKey: providerID)
        drafts.removeValue(forKey: providerID)
        savedDrafts.removeValue(forKey: providerID)
        if selectedProviderID == providerID {
            page = .overview
        }
    }

    // MARK: Drafts
}

#endif
