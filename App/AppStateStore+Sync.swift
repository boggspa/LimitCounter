import Combine
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#endif



@MainActor

// MARK: - AppStateStore (extension)

extension AppStateStore {
    func suggestedRefreshDelay(defaultIntervalSeconds: Int) -> TimeInterval {
        let baseDelay = TimeInterval(max(15, defaultIntervalSeconds))
        let now = Date()
        let resetDates = visibleSnapshots
            .flatMap { snapshot in snapshot.windows.compactMap(\.resetDate) }
            .filter { $0 > .distantPast }

        guard let nearestReset = resetDates.min() else {
            return baseDelay
        }

        let timeUntilReset = nearestReset.timeIntervalSince(now)

        if timeUntilReset <= 0 {
            return min(baseDelay, 60)
        }

        if timeUntilReset <= 30 * 60 {
            return min(baseDelay, max(30, timeUntilReset + 45))
        }

        return baseDelay
    }
    func bootstrap() async {
        guard !hasBootstrapped else { return }
        hasBootstrapped = true

        do {
            try await cloudSync.ensureViewerSubscriptions()
        } catch {
            print("[AppStateStore] CloudKit subscription setup skipped: \(error.localizedDescription)")
        }

        do {
            let recentAlerts = try await cloudSync.fetchRecentAlerts(
                since: Date().addingTimeInterval(-usageResetHistoryRetention),
                limit: 200
            )
            ingestUsageAlerts(recentAlerts)
            #if os(iOS)
            lastSeenAlertDate = recentAlerts.map(\.createdAt).max()
            #endif
        } catch {
            print("[AppStateStore] Reset history backfill skipped: \(error.localizedDescription)")
        }

        #if os(iOS)
        _ = await CloudSnapshotBackgroundRefresher.refreshFromCloudKit()
        let loaded = store.loadSnapshots()
        snapshots = loaded.isEmpty ? Self.initialSnapshots : loaded
        lastSyncDate = loaded.map(\.fetchedAt).max()
        syncErrors = [:]
        #endif
    }
    func refresh(userInitiated: Bool = false) async {
        guard !isSyncing else { return }
        isSyncing = true
        defer { isSyncing = false }
        #if os(macOS)
        let reads = analyticsKeychain.refreshReads(userInitiated: userInitiated)
        refreshModelUsage(reads: reads)
        await syncCoordinator.syncAll(userInitiated: userInitiated, reads: reads) { [weak self] progressiveSnapshots, progressiveErrors in
            guard let self else { return }
            snapshots = progressiveSnapshots.isEmpty ? Self.initialSnapshots : progressiveSnapshots
            syncErrors = progressiveErrors
        }
        reads.finish()
        let loaded = store.loadSnapshots()
        snapshots = loaded.isEmpty ? Self.initialSnapshots : loaded
        lastSyncDate = syncCoordinator.lastSyncDate
        syncErrors = syncCoordinator.syncErrors

        if !loaded.isEmpty {
            let noticedAt = lastSyncDate ?? Date()
            let resetAlerts = UsageResetAlertBuilder.resetAlerts(from: loaded, noticedAt: noticedAt)
            ingestUsageAlerts(resetAlerts)
            await MacLocalNotificationPublisher.shared.processEmittedAlerts(resetAlerts)
            scheduleCloudPublish(loaded)
        }
        #else
        refreshModelUsage()
        _ = await CloudSnapshotBackgroundRefresher.refreshFromCloudKit()
        let loaded = store.loadSnapshots()
        snapshots = loaded.isEmpty ? Self.initialSnapshots : loaded
        lastSyncDate = loaded.map(\.fetchedAt).max()
        syncErrors = [:]
        if !loaded.isEmpty {
            ingestUsageAlerts(
                UsageResetAlertBuilder.resetAlerts(
                    from: loaded,
                    noticedAt: lastSyncDate ?? Date()
                )
            )
        }
        #endif
        pruneStoredUsageAlerts()
    }
    #if os(macOS)
    func bootstrapHeadless() {
        if isHeadlessMode {
            NSApplication.shared.setActivationPolicy(.accessory)
        }
    }
    #endif

    #if os(iOS)
    func handleRemoteNotification(userInfo: [AnyHashable: Any]) async -> Bool {
        guard cloudSync.isCloudKitNotification(userInfo) else {
            return false
        }

        cloudSync.markRemoteNotificationReceived()

        var alerts = cloudSync.extractAlertPayloads(from: userInfo)
        if alerts.isEmpty {
            alerts = (try? await cloudSync.fetchRecentAlerts(since: lastSeenAlertDate)) ?? []
        }
        if let newest = alerts.map(\.createdAt).max() {
            lastSeenAlertDate = newest
        }
        let visible = cloudSync.hasVisibleAlertPayload(userInfo)
        if visible { LocalNotificationPublisher.shared.markDelivered(alerts) }
        // Read the latest account state before deciding whether an old cloud
        // availability event is still actionable.
        await refresh()
        ingestUsageAlerts(alerts)
        if !visible {
            await LocalNotificationPublisher.shared.processIncomingAlerts(alerts)
        }

        return true
    }
    #endif
    #if os(macOS)
    func scheduleCloudPublish(_ snapshots: [QuotaSnapshot]) {
        pendingCloudPublishSnapshots = snapshots

        guard cloudPublishTask == nil else { return }

        cloudPublishTask = Task { @MainActor in
            defer { self.cloudPublishTask = nil }

            while let snapshotsToPublish = self.pendingCloudPublishSnapshots {
                self.pendingCloudPublishSnapshots = nil

                do {
                    let emitted = try await self.cloudSync.publishSnapshots(snapshotsToPublish)
                    await MacLocalNotificationPublisher.shared.processEmittedAlerts(emitted)
                } catch {
                    print("[AppStateStore] Cloud publish skipped: \(error.localizedDescription)")
                }
            }
        }
    }
    #endif
}
