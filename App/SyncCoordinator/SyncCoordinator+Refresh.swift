import Foundation
import OSLog
import WidgetKit

/// Orchestrates fetching from all configured providers.
/// Writes results to QuotaSnapshotStore and triggers widget reload.
/// Main app only — never compiled into widget target.

// MARK: - SyncCoordinator (extension)

extension SyncCoordinator {
    func preservedSnapshotAfterRefreshMiss(
        providerID: ProviderID,
        previousSnapshot: QuotaSnapshot?,
        reason: String
    ) -> QuotaSnapshot? {
        guard let previousSnapshot,
              previousSnapshot.fetchState == .success,
              previousSnapshot.hasContent else {
            return nil
        }

        let shouldPreserve: Bool
        switch providerID {
        case .codexTelemetry:
            shouldPreserve = true
        case .claude, .grok:
            shouldPreserve = true
        case .openai:
            // A transient Codex usage decode/network miss should keep the last
            // good card rather than blanking every meter to "Update failed".
            shouldPreserve = true
        case .kimi:
            // Kimi OAuth tokens rotate every 15 minutes. Permission, network,
            // refresh, and token-race failures must not erase the last good
            // quota snapshot while the user repairs or retries the session.
            shouldPreserve = true
        case .antigravity, .mistral, .deepseek, .cerebras, .meta, .ollama, .qwen, .mimo, .minimax:
            // Local probes, imported sessions, reports, and billing APIs can all miss a
            // refresh transiently. Keep the last truthful reading visible.
            shouldPreserve = true
        default:
            shouldPreserve = false
        }

        guard shouldPreserve else { return nil }

        print("[SyncCoordinator] Preserving previous \(providerID.rawValue) snapshot after refresh miss: \(reason)")
        Self.logger.notice("keeping the previous \(providerID.rawValue, privacy: .public) snapshot after a refresh miss")
        return previousSnapshot
    }
    func fetchSnapshotWithTimeout(
        account: ProviderAccountKey,
        client: any ProviderClient,
        credentials: ProviderCredential?,
        userInitiated: Bool
    ) async throws -> QuotaSnapshot {
        let providerID = account.providerID
        let timeout = providerTimeout(for: providerID)

        return try await withCheckedThrowingContinuation { continuation in
            let state = TimeoutRaceState(continuation)
            let fetchTask = Task {
                do {
                    let snapshot: QuotaSnapshot
                    if let accountClient = client as? any AccountScopedProviderClient {
                        // Clients with per-account caches or keychain items
                        // (Claude) need to know which account this is.
                        snapshot = try await accountClient.fetchSnapshot(
                            credentials: credentials,
                            account: account,
                            userInitiated: userInitiated
                        )
                    } else if let interactiveClient = client as? any UserInitiatedProviderClient {
                        snapshot = try await interactiveClient.fetchSnapshot(
                            credentials: credentials,
                            userInitiated: userInitiated
                        )
                    } else {
                        snapshot = try await client.fetchSnapshot(credentials: credentials)
                    }
                    _ = state.resume(with: .success(snapshot))
                } catch {
                    _ = state.resume(with: .failure(error))
                }
            }

            Task {
                try? await Task.sleep(for: .seconds(timeout))
                let didResume = state.resume(
                    with: .failure(
                        ProviderFetchError.parsingError(
                            "\(providerID.displayName) refresh timed out after \(Int(timeout)) seconds."
                        )
                    )
                )
                if didResume {
                    fetchTask.cancel()
                }
            }
        }
    }
    func providerTimeout(for providerID: ProviderID) -> TimeInterval {
        switch providerID {
        case .codexTelemetry:
            return 30
        case .claude, .chatgpt, .gemini, .ollama:
            return 15
        case .openai, .openaiAPI, .devin, .cursor, .x, .kimi, .grok,
               .mistral, .deepseek, .cerebras, .meta, .openrouter, .minimax:
            return 20
        case .qwen, .mimo:
            return 25
        case .antigravity:
            return 20
        case .heatmap:
            return 5
        }
    }
    func snapshotPreservingCodexTelemetryHistory(
        _ snapshot: QuotaSnapshot,
        previousSnapshot: QuotaSnapshot?
    ) -> QuotaSnapshot {
        guard snapshot.providerID == .codexTelemetry,
              snapshot.fetchState == .success,
              let previousSnapshot,
              previousSnapshot.fetchState == .success,
              !previousSnapshot.events.isEmpty else {
            return snapshot
        }

        let mergedEvents = mergedUsageEventsPreservingHistory(
            current: snapshot.events,
            previous: previousSnapshot.events
        )
        guard mergedEvents != snapshot.events else {
            return snapshot
        }

        print("[SyncCoordinator] Preserved Codex telemetry history: \(snapshot.events.count) current events, \(previousSnapshot.events.count) previous events, \(mergedEvents.count) retained")
        return snapshot.withEvents(mergedEvents)
    }
    func mergedUsageEventsPreservingHistory(
        current: [UsageEvent],
        previous: [UsageEvent],
        now: Date = Date(),
        retention: TimeInterval = 35 * 24 * 60 * 60,
        maxEvents: Int = 5_000,
        maxPerHeatmapBucket: Int = 8
    ) -> [UsageEvent] {
        let cutoff = now.addingTimeInterval(-retention)
        var seenIDs = Set<UUID>()
        var seenKeys = Set<UsageEventSemanticKey>()
        var merged: [UsageEvent] = []

        for event in current + previous {
            guard event.timestamp >= cutoff else { continue }

            let semanticKey = UsageEventSemanticKey(event: event)
            guard seenIDs.insert(event.id).inserted,
                  seenKeys.insert(semanticKey).inserted else {
                continue
            }

            merged.append(event)
        }

        // Re-apply the provider's per-2h-bucket cap to the merged set.
        // Without this, each fetch picks a slightly different "newest 8"
        // for dense recent buckets — stable IDs + unique semantic keys
        // mean those distinct events all survive deduplication and
        // accumulate over time. Heavy recent days balloon past 8 events
        // per bucket, monopolize the global `maxEvents` quota via the
        // newest-first `prefix`, and shove older days off the heatmap.
        // Capping per bucket here bounds total events at
        // 8 × 12 × 35 = 3360 and guarantees the full retention window
        // gets to be represented regardless of how dense recent activity
        // is.
        let sorted = merged.sorted { $0.timestamp > $1.timestamp }
        let calendar = Calendar.current
        var bucketCounts: [SyncHeatmapBucketKey: Int] = [:]
        var capped: [UsageEvent] = []
        capped.reserveCapacity(min(sorted.count, maxEvents))

        for event in sorted {
            let key = SyncHeatmapBucketKey(timestamp: event.timestamp, calendar: calendar)
            guard bucketCounts[key, default: 0] < maxPerHeatmapBucket else {
                continue
            }
            bucketCounts[key, default: 0] += 1
            capped.append(event)
            if capped.count >= maxEvents { break }
        }

        return capped
    }
    /// Errors stay keyed by provider so the setup rail and dashboard need no
    /// second key. A secondary account's message is prefixed with its label,
    /// and a provider's errors accumulate within a sweep: one account
    /// succeeding must not erase another account's failure.
    func applySyncOutcome(_ outcome: ProviderSyncOutcome) {
        let providerID = outcome.account.providerID
        if let errorMessage = outcome.errorMessage {
            let labelled: String
            if outcome.account.isPrimary {
                labelled = errorMessage
            } else {
                let label = outcome.snapshot.accountBadgeText ?? "Account"
                labelled = "\(label): \(errorMessage)"
            }
            if let existing = syncErrors[providerID], !existing.isEmpty, existing != labelled,
               !existing.components(separatedBy: "\n").contains(labelled) {
                syncErrors[providerID] = existing + "\n" + labelled
            } else {
                syncErrors[providerID] = labelled
            }
        }

        store.upsert(outcome.snapshot)
    }
    func coalescedCodexUsageSnapshot(
        in snapshots: [ProviderAccountKey: QuotaSnapshot]
    ) -> QuotaSnapshot? {
        guard let usage = snapshots[.primary(.openai)],
              let telemetry = snapshots[.primary(.codexTelemetry)] else {
            return nil
        }

        let combinedEvents = mergedUsageEventsPreservingHistory(
            current: usage.events,
            previous: telemetry.events
        )
        return QuotaSnapshot(
            id: usage.id,
            providerID: usage.providerID,
            displayName: usage.displayName,
            planName: usage.planName,
            windows: usage.windows,
            stats: usage.stats,
            balances: usage.balances,
            signals: usage.signals,
            events: combinedEvents,
            fetchState: usage.fetchState,
            fetchedAt: max(usage.fetchedAt, telemetry.fetchedAt),
            resetCredits: usage.resetCredits,
            accountSlot: usage.accountSlot,
            accountLabel: usage.accountLabel,
            accountFingerprint: usage.accountFingerprint,
            apiUsage: usage.apiUsage
        )
    }
}
