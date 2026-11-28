import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif

// MARK: - Claude OAuth Token Management

/// Resolved Claude subscription tier, preferably derived from the live OAuth
/// profile and backed by the mirrored keychain metadata when profile lookup
/// is unavailable.
// MARK: - ClaudeHeatmapEventHistory

struct ClaudeHeatmapEventHistory {
    static func merged(
        current: [UsageEvent],
        previous: [UsageEvent],
        now: Date = Date(),
        retentionDays: Int = ClaudeHeatmapEventBucketer.defaultRetentionDays
    ) -> [UsageEvent] {
        let cutoff = now.addingTimeInterval(-Double(retentionDays) * 24 * 60 * 60)
        var eventsByBucket: [ClaudeHeatmapHistoryKey: UsageEvent] = [:]

        for event in previous where event.timestamp >= cutoff {
            eventsByBucket[ClaudeHeatmapHistoryKey(event: event)] = event
        }

        for event in current where event.timestamp >= cutoff {
            let key = ClaudeHeatmapHistoryKey(event: event)
            guard let existing = eventsByBucket[key] else {
                eventsByBucket[key] = event
                continue
            }

            if (event.tokens ?? 0) >= (existing.tokens ?? 0) {
                eventsByBucket[key] = event
            }
        }

        return eventsByBucket.values.sorted { $0.timestamp > $1.timestamp }
    }

    /// Folds TaskWraith's `usage.json` rows into an existing bucket list.
    ///
    /// TaskWraith drives the `claude` CLI, so the runs it reports are the same
    /// runs the transcript scan already counted — appending one list to the
    /// other counts that usage twice, and because `UsageEvent` mints a fresh
    /// `id` per construction the copies never compare equal, so re-appending on
    /// every refresh grew the list without bound (it had reached 44 copies of
    /// every row). Bucketing both sides onto one grid and keeping the larger
    /// side per bucket adds nothing where the transcript already saw the run,
    /// still recovers runs whose transcript was cleaned up along with its
    /// temporary workspace, and is idempotent across refreshes.
    static func mergingAGBench(
        _ agbenchEvents: [UsageEvent],
        into events: [UsageEvent],
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [UsageEvent] {
        guard !agbenchEvents.isEmpty else { return events }
        return merged(
            current: ClaudeHeatmapEventBucketer.bucketing(agbenchEvents, now: now, calendar: calendar),
            previous: events,
            now: now
        )
    }
}






struct ClaudeTranscriptInfo {
    let url: URL
    let modificationDate: Date
}

struct ClaudeLocalMetadata {
    var userID: String?
    var firstStartTime: Date?
    var cachedExtraUsageDisabledReason: String?
    var projectCount: Int?
    var trustedProjectCount: Int?
    var mcpContextCount: Int?
    var enabledMCPServerCount: Int?
    var planDocumentCount: Int?
    var backupCount: Int?
}
