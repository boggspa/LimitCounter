import Combine
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#endif



// MARK: - CloudSnapshotBackgroundRefresher

@MainActor
enum CloudSnapshotBackgroundRefresher {
    private static var refreshTask: Task<Bool, Never>?

    static func refreshFromCloudKit() async -> Bool {
        if let refreshTask { return await refreshTask.value }
        let task = Task { await performRefresh() }
        refreshTask = task
        defer { refreshTask = nil }
        return await task.value
    }

    private static func performRefresh() async -> Bool {
        var analyticsChanged = false
        if let remote = try? await CloudKitSyncService.shared.fetchModelUsage() {
            let cached = ModelUsageArchiveStore.load()
            if remote.generatedAt > cached.generatedAt {
                do { try ModelUsageArchiveStore.save(remote); analyticsChanged = true }
                catch { /* Preserve the last successfully saved archive. */ }
            }
        }
        do {
            let store = QuotaSnapshotStore.shared
            let cachedSnapshots = store.loadSnapshots()
            let remoteSnapshots = try await CloudKitSyncService.shared.fetchRemoteSnapshots(retaining: cachedSnapshots)
            guard !remoteSnapshots.isEmpty else {
                return analyticsChanged
            }

            let didChange = cachedSnapshots != remoteSnapshots

            if didChange {
                store.replaceAll(remoteSnapshots)
            }
            #if os(iOS)
            ProviderAccountRegistry.shared.reconcileSyncedAccounts(from: remoteSnapshots)
            #endif

            WidgetCenter.shared.reloadAllTimelines()
            return didChange || analyticsChanged
        } catch {
            print("[CloudSnapshotBackgroundRefresher] Cloud fetch skipped: \(error.localizedDescription)")
            return analyticsChanged
        }
    }
}

