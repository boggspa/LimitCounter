import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - ClaudeLocalEventScanCoordinator

actor ClaudeLocalEventScanCoordinator {
    static let shared = ClaudeLocalEventScanCoordinator()

    private static let instancesLock = NSLock()
    nonisolated(unsafe) private static var instances: [ProviderAccountKey: ClaudeLocalEventScanCoordinator] = [:]

    /// Each account scans its own config folder, so each keeps its own
    /// in-flight task and cached buckets.
    static func forAccount(_ account: ProviderAccountKey) -> ClaudeLocalEventScanCoordinator {
        guard !account.isPrimary else { return shared }
        instancesLock.lock()
        defer { instancesLock.unlock() }
        if let existing = instances[account] { return existing }
        let coordinator = ClaudeLocalEventScanCoordinator()
        instances[account] = coordinator
        return coordinator
    }

    private var activeTask: Task<[UsageEvent], Never>?
    private var cachedEvents: [UsageEvent] = []
    private var cachedAt: Date?

    func cachedEvents(maxAge: TimeInterval, now: Date = Date()) -> [UsageEvent]? {
        guard let cachedAt, now.timeIntervalSince(cachedAt) < maxAge else {
            return nil
        }
        return cachedEvents
    }

    func startIfIdle(_ operation: @escaping @Sendable () async -> [UsageEvent]) -> Task<[UsageEvent], Never>? {
        guard activeTask == nil else {
            return nil
        }

        let task = Task {
            await operation()
        }
        activeTask = task

        Task {
            let events = await task.value
            finish(events: events)
        }

        return task
    }

    private func finish(events: [UsageEvent]) {
        cachedEvents = events
        cachedAt = Date()
        activeTask = nil
    }
}

