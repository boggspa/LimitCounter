import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - ClaudeHeatmapHistoryKey

struct ClaudeHeatmapHistoryKey: Hashable {
    let timestamp: Date
    let model: String
    let type: UsageEvent.EventType

    init(event: UsageEvent) {
        timestamp = event.timestamp
        model = event.model ?? ""
        type = event.type
    }
}


// MARK: - ClaudeHeatmapBucketKey

struct ClaudeHeatmapBucketKey: Hashable {
    let dayStart: Date
    let row: Int

    init(date: Date, calendar: Calendar) {
        dayStart = calendar.startOfDay(for: date)
        let hour = calendar.component(.hour, from: date)
        row = max(0, min(11, hour / 2))
    }

    func bucketStart(calendar: Calendar) -> Date {
        calendar.date(byAdding: .hour, value: row * 2, to: dayStart)
            ?? dayStart.addingTimeInterval(Double(row * 2) * 60 * 60)
    }
}

