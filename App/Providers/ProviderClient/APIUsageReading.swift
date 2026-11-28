import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - APIUsageReading

struct APIUsageReading: Equatable {
    let total: Double
    let currency: String
    let bucketCount: Int
    let lineItemCount: Int
}


// MARK: - APIUsagePeriod

/// The UTC calendar month containing `now`: [first of the month, now) plus
/// the next month boundary. `end` is truncated to the minute so repeated
/// reads inside a minute ask the same question.
struct APIUsagePeriod: Equatable {
    let start: Date
    let end: Date
    let nextReset: Date

    static func utcMonthToDate(now: Date) -> APIUsagePeriod {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .current
        let start = calendar.date(from: calendar.dateComponents([.year, .month], from: now)) ?? now
        let nextReset = calendar.date(byAdding: .month, value: 1, to: start) ?? start
        let truncated = Date(timeIntervalSince1970: floor(now.timeIntervalSince1970 / 60) * 60)
        return APIUsagePeriod(start: start, end: max(truncated, start.addingTimeInterval(60)), nextReset: nextReset)
    }
}

