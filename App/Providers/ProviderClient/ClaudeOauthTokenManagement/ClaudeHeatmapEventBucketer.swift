import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - ClaudeHeatmapEventBucketer

struct ClaudeHeatmapEventBucketer {
    static let defaultRetentionDays = 35

    static func events(
        from records: [ClaudeUsageRecord],
        now: Date = Date(),
        calendar: Calendar = .current,
        retentionDays: Int = defaultRetentionDays
    ) -> [UsageEvent] {
        bucketing(
            records.map {
                UsageEvent(timestamp: $0.timestamp, tokens: $0.tokens, model: "Claude", type: .bucket)
            },
            now: now,
            calendar: calendar,
            retentionDays: retentionDays
        )
    }

    /// Folds arbitrary usage events onto the same 2-hour grid the transcript
    /// scan produces, so a second source of Claude usage can be merged against
    /// that scan *by key* rather than concatenated onto it.
    static func bucketing(
        _ events: [UsageEvent],
        now: Date = Date(),
        calendar: Calendar = .current,
        retentionDays: Int = defaultRetentionDays
    ) -> [UsageEvent] {
        let horizon = now.addingTimeInterval(-Double(retentionDays) * 24 * 60 * 60)
        var tokenTotals: [ClaudeHeatmapBucketKey: Double] = [:]
        var bucketStarts: [ClaudeHeatmapBucketKey: Date] = [:]

        for event in events where event.timestamp >= horizon {
            let key = ClaudeHeatmapBucketKey(date: event.timestamp, calendar: calendar)
            tokenTotals[key, default: 0] += event.tokens ?? 0
            bucketStarts[key] = key.bucketStart(calendar: calendar)
        }

        return tokenTotals.compactMap { key, tokens in
            guard let bucketStart = bucketStarts[key], tokens > 0 else { return nil }
            return UsageEvent(
                timestamp: bucketStart,
                tokens: tokens,
                model: "Claude",
                type: .bucket
            )
        }
        .sorted { $0.timestamp > $1.timestamp }
    }
}

