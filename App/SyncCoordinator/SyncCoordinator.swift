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
    let signalDetector = SnapshotSignalDetector()
    var clients: [ProviderID: any ProviderClient]
    private let maximumConcurrentRefreshes = 3
    /// Provider refresh failures, which `print` loses once the app is
    /// launched from Finder.
    static let logger = Logger(subsystem: "com.chrisizatt.LLMUsageCounter", category: "sync")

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
        reads: KeychainService.RefreshReads? = nil,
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
                        userInitiated: userInitiated,
                        reads: reads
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
                            userInitiated: userInitiated,
                            reads: reads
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

    // MARK: - Private

}





