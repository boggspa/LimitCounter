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
    func syncOutcome(
        account: ProviderAccountKey,
        client: any ProviderClient,
        previousSnapshot: QuotaSnapshot?,
        userInitiated: Bool
    ) async -> ProviderSyncOutcome {
        let credential = keychain.credential(for: account)
        return stamped(
            await rawSyncOutcome(
                account: account,
                client: client,
                credential: credential,
                previousSnapshot: previousSnapshot,
                userInitiated: userInitiated
            ),
            credential: credential
        )
    }
    func rawSyncOutcome(
        account: ProviderAccountKey,
        client: any ProviderClient,
        credential: ProviderCredential?,
        previousSnapshot: QuotaSnapshot?,
        userInitiated: Bool
    ) async -> ProviderSyncOutcome {
        let providerID = account.providerID
        print("[SyncCoordinator] Credential for \(account.rawValue): \(credential != nil ? "present" : "nil")")

        // Allow auto-discovery clients (local logs, Devin, Cursor,
        // Gemini, Grok) to proceed without stored credentials. Grok can
        // run from the local ~/.grok CLI folder in development builds or
        // fall back to TaskWraith activity data when that bookmark exists.
        let canAutoDiscover =
            client is ClaudeProviderClient
            || client is CodexTelemetryProviderClient
            || client is ChatGPTLocalProviderClient
            || client is DevinProviderClient
            || client is CursorProviderClient
            || client is GeminiProviderClient
            || client is GrokProviderClient
            || client is AntigravityProviderClient
            || client is MistralProviderClient
            || client is CerebrasProviderClient
            || client is MetaProviderClient
        // A secondary account has no ambient source: it exists only through
        // the credential (folder grant, session, token) the user gave it.
        guard credential != nil || (account.isPrimary && (client is MockProviderClient || canAutoDiscover)) else {
            print("[SyncCoordinator] No credentials for \(providerID.rawValue), skipping")
            if let preservedSnapshot = preservedSnapshotAfterRefreshMiss(
                providerID: providerID,
                previousSnapshot: previousSnapshot,
                reason: "missing credentials"
            ) {
                return ProviderSyncOutcome(
                    account: account,
                    snapshot: preservedSnapshot,
                    errorMessage: nil
                )
            }

            return ProviderSyncOutcome(
                account: account,
                snapshot: QuotaSnapshot(
                    providerID: providerID,
                    displayName: providerID.snapshotDisplayName,
                    planName: nil,
                    windows: [],
                    fetchState: .notConfigured
                ),
                errorMessage: nil
            )
        }

        do {
            print("[SyncCoordinator] Calling fetchSnapshot for \(providerID.rawValue)")
            let snapshot = try await fetchSnapshotWithTimeout(
                account: account,
                client: client,
                credentials: credential,
                userInitiated: userInitiated
            )
            print("[SyncCoordinator] Got snapshot for \(providerID.rawValue): \(snapshot.windows.count) windows")
            let historyPreservedSnapshot = snapshotPreservingCodexTelemetryHistory(
                snapshot,
                previousSnapshot: previousSnapshot
            )
            // A snapshot written without one of the provider's sources still
            // says why, beside the fresh card.
            let partialWarning = await (client as? any ProviderPartialRefreshReporting)?
                .takePartialRefreshWarning()
            return ProviderSyncOutcome(
                account: account,
                snapshot: signalDetector.enrichedSnapshot(from: historyPreservedSnapshot, previousSnapshot: previousSnapshot),
                errorMessage: partialWarning
            )
        } catch ProviderFetchError.notConfigured {
            print("[SyncCoordinator] Not configured error for \(providerID.rawValue)")
            if let preservedSnapshot = preservedSnapshotAfterRefreshMiss(
                providerID: providerID,
                previousSnapshot: previousSnapshot,
                reason: "not configured"
            ) {
                return ProviderSyncOutcome(
                    account: account,
                    snapshot: preservedSnapshot,
                    errorMessage: nil
                )
            }

            return ProviderSyncOutcome(
                account: account,
                snapshot: QuotaSnapshot(
                    providerID: providerID,
                    displayName: providerID.displayName,
                    planName: nil,
                    windows: [],
                    fetchState: .notConfigured
                ),
                errorMessage: nil
            )
        } catch ProviderFetchError.credentialExpired(let message) {
            print("[SyncCoordinator] Expired credential for \(providerID.rawValue): \(message)")
            Self.logRefreshFailure(providerID, message)
            if let preservedSnapshot = preservedSnapshotAfterRefreshMiss(
                providerID: providerID,
                previousSnapshot: previousSnapshot,
                reason: message
            ) {
                return ProviderSyncOutcome(
                    account: account,
                    snapshot: preservedSnapshot,
                    errorMessage: message
                )
            }

            return ProviderSyncOutcome(
                account: account,
                snapshot: QuotaSnapshot(
                    providerID: providerID,
                    displayName: providerID.snapshotDisplayName,
                    planName: nil,
                    windows: [],
                    fetchState: .notConfigured
                ),
                errorMessage: message
            )
        } catch {
            let message = (error as? ProviderFetchError)?.errorDescription
                ?? error.localizedDescription
            print("[SyncCoordinator] Error for \(providerID.rawValue): \(message)")
            Self.logRefreshFailure(providerID, message)

            // A Codex folder now signed in to another account: the previous
            // snapshot may already be that account's, so it is not kept.
            if !(error is CodexAccountSwitchedError),
               let preservedSnapshot = preservedSnapshotAfterRefreshMiss(
                providerID: providerID,
                previousSnapshot: previousSnapshot,
                reason: message
            ) {
                return ProviderSyncOutcome(
                    account: account,
                    snapshot: preservedSnapshot,
                    errorMessage: message
                )
            }

            // Write an error-state snapshot so UI reflects the failure
            let errSnap = QuotaSnapshot(
                providerID: providerID,
                displayName: providerID.snapshotDisplayName,
                planName: nil,
                windows: [],
                fetchState: .error
            )
            return ProviderSyncOutcome(
                account: account,
                snapshot: errSnap,
                errorMessage: message
            )
        }
    }
}
