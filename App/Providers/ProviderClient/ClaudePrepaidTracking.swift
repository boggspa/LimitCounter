import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - ClaudePrepaidTracking

enum ClaudePrepaidTracking {
    static func dateString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        return formatter.string(from: date)
    }

    static func startDate(_ value: String) -> Date? {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        formatter.isLenient = false
        guard let date = formatter.date(from: value), dateString(date) == value else { return nil }
        return date
    }

    static func amount(in credentials: ProviderCredential?) -> Double? {
        guard let text = credentials?.extraFields?[APIUsageCredentialField.anthropicPrepaidAmountUSD],
              let amount = APIUsageCostReportParser.decimal(text.trimmingCharacters(in: .whitespacesAndNewlines)),
              amount >= 0 else { return nil }
        return amount
    }
}

