import Foundation
import OSLog
import WidgetKit

/// Orchestrates fetching from all configured providers.
/// Writes results to QuotaSnapshotStore and triggers widget reload.
/// Main app only — never compiled into widget target.

// MARK: - SyncCoordinator (extension)

extension SyncCoordinator {

    /// Kimi's messages are written by `KimiProviderClient` and never carry
    /// request or token material, so they are logged readable. Other
    /// providers' messages can quote response bodies and stay redacted.
    static func logRefreshFailure(_ providerID: ProviderID, _ message: String) {
        if providerID == .kimi {
            logger.error("kimi refresh failed: \(message, privacy: .public)")
        } else {
            logger.error("\(providerID.rawValue, privacy: .public) refresh failed: \(message, privacy: .private)")
        }
    }
    /// Every account the sweep refreshes, in dashboard order: each registered
    /// provider's primary account, then the secondary accounts the user added
    /// under it. A provider that cannot hold extra accounts contributes only
    /// its primary, whatever the registry says.
    func scheduledAccounts() -> [(account: ProviderAccountKey, client: any ProviderClient)] {
        ProviderID.allCases.flatMap { providerID -> [(account: ProviderAccountKey, client: any ProviderClient)] in
            guard let client = clients[providerID] else { return [] }
            return accountKeys(for: providerID).map { ($0, client) }
        }
    }
    func accountKeys(for providerID: ProviderID) -> [ProviderAccountKey] {
        guard providerID.supportsAdditionalAccounts else { return [.primary(providerID)] }
        return ProviderAccountRegistry.shared.keys(for: providerID)
    }
    /// Provider order first, then primary before secondaries in the order they
    /// were added. Snapshots for accounts no longer in the registry (removed
    /// while a sweep was in flight) drop out here rather than lingering.
    func orderedSnapshots(_ merged: [ProviderAccountKey: QuotaSnapshot]) -> [QuotaSnapshot] {
        ProviderID.allCases.flatMap { providerID -> [QuotaSnapshot] in
            accountKeys(for: providerID).compactMap { merged[$0] }
        }
    }
    /// Files the outcome under the account the sweep scheduled. Provider
    /// clients know nothing about slots, so every snapshot they return — and
    /// every placeholder written on their behalf — is stamped here.
    func stamped(_ outcome: ProviderSyncOutcome, credential: ProviderCredential?) -> ProviderSyncOutcome {
        let account = outcome.account
        let label = account.isPrimary ? nil : ProviderAccountRegistry.shared.label(for: account)
        let fingerprint = outcome.snapshot.accountFingerprint
            ?? Self.derivedFingerprint(for: account.providerID, credential: credential)
        return ProviderSyncOutcome(
            account: account,
            snapshot: outcome.snapshot.withAccount(slot: account.slot, label: label, fingerprint: fingerprint),
            errorMessage: outcome.errorMessage
        )
    }
    /// Providers that report no identity of their own get one from the account
    /// identifier the credential carries (Codex's ChatGPT account id, an OpenAI
    /// project id, a Cursor team id). Claude's `accountIdentifier` field holds a
    /// pasted token, never an identity, so it is excluded.
    static func derivedFingerprint(for providerID: ProviderID, credential: ProviderCredential?) -> String? {
        guard providerID != .claude,
              let identifier = credential?.normalizedAccountIdentifier,
              !identifier.isEmpty else {
            return nil
        }
        return ProviderAccountFingerprint.make(providerID: providerID, components: [identifier])
    }
}
