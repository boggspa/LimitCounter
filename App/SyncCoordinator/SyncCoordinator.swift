import Foundation
import OSLog
import WidgetKit

/// Orchestrates fetching from all configured providers.
/// Writes results to QuotaSnapshotStore and triggers widget reload.
/// Main app only — never compiled into widget target.
// MARK: - SyncCoordinator
@MainActor
final class SyncCoordinator {

    var isSyncing = false
    var lastSyncDate: Date?
    var syncErrors: [ProviderID: String] = [:]

    let store: QuotaSnapshotStore
    let keychain: KeychainService
    private let signalDetector = SnapshotSignalDetector()
    private var clients: [ProviderID: any ProviderClient]
    private let maximumConcurrentRefreshes = 3
    /// Provider refresh failures, which `print` loses once the app is
    /// launched from Finder.
    static let logger = Logger(subsystem: "com.chrisizatt.LLMUsageCounter", category: "sync")

    /// Kimi's messages are written by `KimiProviderClient` and never carry
    /// request or token material, so they are logged readable. Other
    /// providers' messages can quote response bodies and stay redacted.
    private static func logRefreshFailure(_ providerID: ProviderID, _ message: String) {
        if providerID == .kimi {
            logger.error("kimi refresh failed: \(message, privacy: .public)")
        } else {
            logger.error("\(providerID.rawValue, privacy: .public) refresh failed: \(message, privacy: .private)")
        }
    }
    private let refreshStartSpacingNanoseconds: UInt64 = 175_000_000

    init(
        store: QuotaSnapshotStore? = nil,
        keychain: KeychainService? = nil,
        clients: [ProviderID: any ProviderClient] = [:]
    ) {
        self.store = store ?? .shared
        self.keychain = keychain ?? .shared
        self.clients = clients
    }

    // MARK: - Client Registration

    func register(_ client: any ProviderClient) {
        clients[client.providerID] = client
    }

    // MARK: - Sync

    /// Fetches all registered providers with bounded, staggered concurrency.
    /// The progress callback runs on the main actor after each provider lands.
    func syncAll(
        userInitiated: Bool = false,
        onProgress: (([QuotaSnapshot], [ProviderID: String]) -> Void)? = nil
    ) async {
        guard !isSyncing else { return }
        isSyncing = true
        defer { isSyncing = false }
        syncErrors = [:]

        let storedSnapshots = store.loadSnapshots()
        let previousSnapshots = Dictionary(
            storedSnapshots.map { ($0.accountKey, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        var mergedSnapshots = previousSnapshots
        let scheduledAccounts = scheduledAccounts()
        let startGate = ProviderRefreshStartGate(
            spacingNanoseconds: refreshStartSpacingNanoseconds
        )

        // Keep only a small number of account requests in flight. The start
        // gate also spaces launches within each rolling chunk so keychain and
        // network work do not arrive as a burst.
        await withTaskGroup(of: (account: ProviderAccountKey, outcome: ProviderSyncOutcome).self) { group in
            var nextAccountIndex = 0
            let initialCount = min(maximumConcurrentRefreshes, scheduledAccounts.count)

            for _ in 0..<initialCount {
                let scheduled = scheduledAccounts[nextAccountIndex]
                nextAccountIndex += 1
                group.addTask {
                    await startGate.waitForTurn()
                    let outcome = await self.syncOutcome(
                        account: scheduled.account,
                        client: scheduled.client,
                        previousSnapshot: previousSnapshots[scheduled.account],
                        userInitiated: userInitiated
                    )
                    return (scheduled.account, outcome)
                }
            }

            while let (account, outcome) = await group.next() {
                mergedSnapshots[account] = outcome.snapshot
                applySyncOutcome(outcome)

                if account.isPrimary,
                   (account.providerID == .openai || account.providerID == .codexTelemetry),
                   let coalesced = coalescedCodexUsageSnapshot(in: mergedSnapshots) {
                    mergedSnapshots[.primary(.openai)] = coalesced
                    store.upsert(coalesced)
                }

                onProgress?(orderedSnapshots(mergedSnapshots), syncErrors)

                if nextAccountIndex < scheduledAccounts.count {
                    let scheduled = scheduledAccounts[nextAccountIndex]
                    nextAccountIndex += 1
                    group.addTask {
                        await startGate.waitForTurn()
                        let outcome = await self.syncOutcome(
                            account: scheduled.account,
                            client: scheduled.client,
                            previousSnapshot: previousSnapshots[scheduled.account],
                            userInitiated: userInitiated
                        )
                        return (scheduled.account, outcome)
                    }
                }
            }
        }

        // Re-run coalescence with the final pair so the atomic final ordering
        // matches every progressive update.
        if let coalesced = coalescedCodexUsageSnapshot(in: mergedSnapshots) {
            mergedSnapshots[.primary(.openai)] = coalesced
        }

        store.replaceAll(orderedSnapshots(mergedSnapshots))

        lastSyncDate = Date()

        // Notify WidgetKit to rebuild timelines with fresh data
        WidgetCenter.shared.reloadAllTimelines()
    }

    /// Fetches every account of a single provider.
    func sync(providerID: ProviderID, userInitiated: Bool = true) async {
        print("[SyncCoordinator] Starting sync for \(providerID.rawValue)")

        // Handle Codex/OpenAI coalescence special case
        if providerID == .openai || providerID == .codexTelemetry {
            await syncAll(userInitiated: userInitiated) // Simpler to re-sync both to ensure events are merged correctly
            return
        }

        guard let client = clients[providerID] else {
            print("[SyncCoordinator] No client registered for \(providerID.rawValue)")
            return
        }

        // This provider's errors are about to be re-derived from scratch.
        syncErrors.removeValue(forKey: providerID)
        for account in accountKeys(for: providerID) {
            let outcome = await syncOutcome(
                account: account,
                client: client,
                previousSnapshot: store.snapshot(for: account),
                userInitiated: userInitiated
            )
            applySyncOutcome(outcome)
        }
        lastSyncDate = Date()

        WidgetCenter.shared.reloadAllTimelines()
        print("[SyncCoordinator] Finished sync for \(providerID.rawValue)")
    }

    // MARK: - Accounts

    /// Every account the sweep refreshes, in dashboard order: each registered
    /// provider's primary account, then the secondary accounts the user added
    /// under it. A provider that cannot hold extra accounts contributes only
    /// its primary, whatever the registry says.
    private func scheduledAccounts() -> [(account: ProviderAccountKey, client: any ProviderClient)] {
        ProviderID.allCases.flatMap { providerID -> [(account: ProviderAccountKey, client: any ProviderClient)] in
            guard let client = clients[providerID] else { return [] }
            return accountKeys(for: providerID).map { ($0, client) }
        }
    }

    private func accountKeys(for providerID: ProviderID) -> [ProviderAccountKey] {
        guard providerID.supportsAdditionalAccounts else { return [.primary(providerID)] }
        return ProviderAccountRegistry.shared.keys(for: providerID)
    }

    /// Provider order first, then primary before secondaries in the order they
    /// were added. Snapshots for accounts no longer in the registry (removed
    /// while a sweep was in flight) drop out here rather than lingering.
    private func orderedSnapshots(_ merged: [ProviderAccountKey: QuotaSnapshot]) -> [QuotaSnapshot] {
        ProviderID.allCases.flatMap { providerID -> [QuotaSnapshot] in
            accountKeys(for: providerID).compactMap { merged[$0] }
        }
    }

    /// Files the outcome under the account the sweep scheduled. Provider
    /// clients know nothing about slots, so every snapshot they return — and
    /// every placeholder written on their behalf — is stamped here.
    private func stamped(_ outcome: ProviderSyncOutcome, credential: ProviderCredential?) -> ProviderSyncOutcome {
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

    // MARK: - Private

    private func syncOutcome(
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

    private func rawSyncOutcome(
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





struct ProviderSyncOutcome {
    let account: ProviderAccountKey
    let snapshot: QuotaSnapshot
    let errorMessage: String?
}
