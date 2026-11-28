import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - MetaBillingReset

enum MetaBillingReset {
    /// First instant of the next local calendar month (TaskWraith soft-budget reset).
    static func nextResetDate(from now: Date, calendar: Calendar = .current) -> Date {
        let monthStart = calendar.date(from: calendar.dateComponents([.year, .month], from: now))
            ?? calendar.startOfDay(for: now)
        return calendar.date(byAdding: .month, value: 1, to: monthStart)
            ?? now.addingTimeInterval(30 * 86_400)
    }
}

