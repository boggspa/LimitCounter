import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - MistralProviderClient (extension)

extension MistralProviderClient {

    /// A reading describes one billing period; once that period resets, its
    /// numbers belong to a month that is over. Without a reset date it is
    /// trusted for the calendar month (UTC) it was taken in.
    static func isCurrent(_ entry: MistralWebReadingCache.Entry, now: Date) -> Bool {
        if let periodEnd = entry.reading.periodEnd {
            return periodEnd > now
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return calendar.isDate(entry.fetchedAt, equalTo: now, toGranularity: .month)
    }
    /// Absolute, so the message — and the CloudKit status hash built from it —
    /// stays the same on every fetch that falls back to the same reading.
    static func readingStamp(_ date: Date) -> String {
        date.formatted(.dateTime.day().month(.abbreviated).hour().minute())
    }
}
