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
    let horizon: Date
    private let calendar: Calendar
    private var tokenTotals: [ClaudeHeatmapBucketKey: Double] = [:]

    init(now: Date, calendar: Calendar = .current, retentionDays: Int = defaultRetentionDays) {
        self.calendar = calendar
        horizon = now.addingTimeInterval(-Double(retentionDays) * 24 * 60 * 60)
    }

    mutating func add(timestamp: Date, tokens: Double) {
        guard timestamp >= horizon else { return }
        let key = ClaudeHeatmapBucketKey(date: timestamp, calendar: calendar)
        tokenTotals[key, default: 0] += tokens
    }

    var events: [UsageEvent] {
        tokenTotals.compactMap { key, tokens -> UsageEvent? in
            guard tokens > 0 else { return nil }
            return UsageEvent(
                timestamp: key.bucketStart(calendar: calendar),
                tokens: tokens,
                model: "Claude",
                type: .bucket
            )
        }
        .sorted { $0.timestamp > $1.timestamp }
    }

    static func events(
        from records: [ClaudeUsageRecord],
        now: Date = Date(),
        calendar: Calendar = .current,
        retentionDays: Int = defaultRetentionDays
    ) -> [UsageEvent] {
        var buckets = Self(now: now, calendar: calendar, retentionDays: retentionDays)
        for record in records {
            buckets.add(timestamp: record.timestamp, tokens: record.tokens)
        }
        return buckets.events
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
        var buckets = Self(now: now, calendar: calendar, retentionDays: retentionDays)
        for event in events {
            buckets.add(timestamp: event.timestamp, tokens: event.tokens ?? 0)
        }
        return buckets.events
    }
}

