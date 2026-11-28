import Foundation
import OSLog
import WidgetKit

/// Orchestrates fetching from all configured providers.
/// Writes results to QuotaSnapshotStore and triggers widget reload.
/// Main app only — never compiled into widget target.

// MARK: - ProviderRefreshStartGate

actor ProviderRefreshStartGate {
    private let spacingNanoseconds: UInt64
    private var nextStartNanoseconds: UInt64 = 0

    init(spacingNanoseconds: UInt64) {
        self.spacingNanoseconds = spacingNanoseconds
    }

    func waitForTurn() async {
        let now = DispatchTime.now().uptimeNanoseconds
        let scheduledStart = max(now, nextStartNanoseconds)
        nextStartNanoseconds = scheduledStart &+ spacingNanoseconds

        guard scheduledStart > now else { return }
        try? await Task.sleep(nanoseconds: scheduledStart - now)
    }
}


// MARK: - TimeoutRaceState

final class TimeoutRaceState<Value>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<Value, Error>?

    init(_ continuation: CheckedContinuation<Value, Error>) {
        self.continuation = continuation
    }

    // Releasing this lock-protected state requires no actor hop. Explicit
    // isolation also avoids Swift 6.2's iOS Release optimizer crash in deinit.
    nonisolated deinit {}

    func resume(with result: Result<Value, Error>) -> Bool {
        lock.lock()
        guard let continuation else {
            lock.unlock()
            return false
        }
        self.continuation = nil
        lock.unlock()

        continuation.resume(with: result)
        return true
    }
}


// MARK: - UsageEventSemanticKey

struct UsageEventSemanticKey: Hashable {
    let timestampBucket: Int64
    let tokenBucket: Int64
    let model: String
    let type: UsageEvent.EventType

    init(event: UsageEvent) {
        timestampBucket = Int64((event.timestamp.timeIntervalSince1970 * 1_000).rounded())
        tokenBucket = Int64(((event.tokens ?? -1) * 1_000).rounded())
        model = (event.model ?? "").lowercased()
        type = event.type
    }
}


// MARK: - SyncHeatmapBucketKey

/// 2-hour-row × day bucket used to apply the heatmap's per-cell cap when
/// merging Codex telemetry history. Matches `CodexTelemetryBucketKey` in
/// CodexTelemetryProviderClient — kept as a separate private struct here
/// rather than imported, so SyncCoordinator stays self-contained.
struct SyncHeatmapBucketKey: Hashable {
    let dayStart: Date
    let row: Int

    init(timestamp: Date, calendar: Calendar) {
        dayStart = calendar.startOfDay(for: timestamp)
        row = calendar.component(.hour, from: timestamp) / 2
    }
}

