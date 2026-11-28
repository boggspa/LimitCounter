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
    func accounts(for providerID: ProviderID) -> [ProviderAccountRecord] {
        accounts.accounts(for: providerID)
    }
    func canAddAccount(for providerID: ProviderID) -> Bool {
        accounts.canAddAccount(for: providerID)
    }
    func accountHealth(for key: ProviderAccountKey) -> ProviderSetupHealth {
        accountHealth[key] ?? .notSetUp
    }
    func accountLabel(for key: ProviderAccountKey) -> String? {
        accounts.label(for: key)
    }
    func renameAccount(_ key: ProviderAccountKey, to label: String) {
        accounts.rename(key, to: label)
    }
    /// A secondary account is configured or it is not; the coordinator files
    /// its sync errors under the provider with the account's label in front.
    func resolvedAccountHealth(for key: ProviderAccountKey) -> ProviderSetupHealth {
        guard store.hasCredential(for: key) else { return .notSetUp }
        if let label = accounts.label(for: key),
           let line = syncErrors[key.providerID]?
                .components(separatedBy: "\n")
                .first(where: { $0.hasPrefix("\(label): ") }) {
            let message = String(line.dropFirst(label.count + 2))
            if !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                return .needsAttention(message)
            }
        }
        return .connected
    }
    /// Clears the stored error for one provider, for the cases where the user
    /// has demonstrably fixed it — a fresh credential or a successful import.
    /// A plain visit to the form is not one of those.
    func clearSyncError(for providerID: ProviderID) {
        syncErrors.removeValue(forKey: providerID)
    }
    func resolvedHealth(for providerID: ProviderID) -> ProviderSetupHealth {
        let hasCredential = store.hasCredential(for: providerID)
        let canAutoDiscover = ProviderSetupPolicy.canAutoDiscover(providerID, home: home)

        // A sync error only means "needs attention" once the provider is set up.
        // Before that it is just the provider not being configured yet.
        if hasCredential || canAutoDiscover,
           let message = syncErrors[providerID],
           !message.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .needsAttention(message)
        }

        switch ProviderSetupPolicy.status(hasCredential: hasCredential, canAutoDiscover: canAutoDiscover) {
        case .configured: return .connected
        case .autoDiscoverable: return .autoDetected
        case .needsSetup: return .notSetUp
        }
    }
}

#endif
