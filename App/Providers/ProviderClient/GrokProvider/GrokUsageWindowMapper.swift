import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - GrokUsageWindowMapper

nonisolated enum GrokUsageWindowMapper {
    static func usageCreditBalances(from snapshot: GrokUsageSnapshot) -> [QuotaBalance] {
        guard snapshot.isObserved, let amount = snapshot.prepaidBalanceUSD,
              amount.isFinite, amount >= 0 else { return [] }
        return [QuotaBalance(label: "Usage Credits", amount: amount, unit: "USD",
                             subtitle: "Remaining purchased credits reported by Grok")]
    }

    static func quotaWindow(from snapshot: GrokUsageSnapshot, now: Date = Date()) -> QuotaWindow? {
        guard snapshot.isObserved else { return nil }
        let usageKind = snapshot.usageKind?.lowercased() ?? ""
        if usageKind.contains("weekly") {
            return weeklyQuotaWindow(from: snapshot, now: now)
        }
        if usageKind.contains("credit") {
            return legacyCreditWindow(from: snapshot, now: now)
        }
        if let weeklyWindow = weeklyQuotaWindow(from: snapshot, now: now) {
            return weeklyWindow
        }
        return legacyCreditWindow(from: snapshot, now: now)
    }

    static func weeklyQuotaWindow(from snapshot: GrokUsageSnapshot, now: Date = Date()) -> QuotaWindow? {
        let usageKind = snapshot.usageKind?.lowercased() ?? ""
        let resetText = GrokTextUtilities.firstNonEmpty(
            snapshot.weeklyResetAtText,
            snapshot.nextResetText,
            snapshot.resetAtText
        )
        let hasWeeklySignal = usageKind.contains("weekly")
            || snapshot.weeklyLimitUsedPercent != nil
            || snapshot.weeklyUsedPercent != nil
            || snapshot.limitUsedPercent != nil
            || snapshot.usedPercent != nil
            || snapshot.weeklyLimitUsedDisplay?.isEmpty == false
            || snapshot.weeklyUsedDisplay?.isEmpty == false
            || snapshot.weeklyLimitLeftPercent != nil
            || snapshot.weeklyLeftPercent != nil
            || snapshot.limitLeftPercent != nil
            || snapshot.remainingPercent != nil
            || snapshot.weeklyLimitLeftDisplay?.isEmpty == false
            || snapshot.weeklyLeftDisplay?.isEmpty == false
            || resetText?.localizedCaseInsensitiveContains("weekly") == true
        guard hasWeeklySignal else { return nil }

        let directUsed = firstFinite(
            snapshot.weeklyLimitUsedPercent,
            snapshot.weeklyUsedPercent,
            snapshot.limitUsedPercent,
            snapshot.usedPercent,
            parsePercent(GrokTextUtilities.firstNonEmpty(snapshot.weeklyLimitUsedDisplay, snapshot.weeklyUsedDisplay))
        )
        let left = firstFinite(
            snapshot.weeklyLimitLeftPercent,
            snapshot.weeklyLeftPercent,
            snapshot.limitLeftPercent,
            snapshot.remainingPercent,
            parsePercent(GrokTextUtilities.firstNonEmpty(snapshot.weeklyLimitLeftDisplay, snapshot.weeklyLeftDisplay))
        )

        let usedPercent: Double
        if let directUsed {
            usedPercent = GrokTextUtilities.clampedPercent(directUsed)
        } else if let left {
            usedPercent = GrokTextUtilities.clampedPercent(100 - left)
        } else {
            return nil
        }

        let resetDate = parseResetDate(
            iso: GrokTextUtilities.firstNonEmpty(snapshot.weeklyResetAt, snapshot.nextResetAt, snapshot.resetAt),
            text: resetText,
            refreshedAt: snapshot.refreshedAt,
            now: now
        )
        if let resetDate, resetDate < now.addingTimeInterval(-5 * 60) {
            return nil
        }

        return QuotaWindow(
            label: "Weekly",
            windowKind: .weekly,
            used: usedPercent,
            total: 100,
            resetDate: resetDate,
            unit: "%",
            subtitle: resetText.map { "Weekly limit resets \(formatResetText($0))" } ?? "Grok weekly usage limit"
        )
    }

    static func legacyCreditWindow(from snapshot: GrokUsageSnapshot, now: Date = Date()) -> QuotaWindow? {
        guard let percent = firstFinite(
            snapshot.creditsUsedPercent,
            parsePercent(snapshot.creditsUsedDisplay)
        ) else {
            return nil
        }

        let resetText = snapshot.resetAtText
        let resetDate = parseResetDate(
            iso: snapshot.resetAt,
            text: resetText,
            refreshedAt: snapshot.refreshedAt,
            now: now
        )

        // The old monthly credit snapshot can remain on disk after Grok has
        // switched to weekly quota output. Avoid rendering an expired legacy
        // "Credits" row as if it were current data.
        if let resetDate, resetDate < now {
            return nil
        }
        guard resetDate != nil else { return nil }

        return QuotaWindow(
            label: "Credits",
            windowKind: .sliding,
            used: GrokTextUtilities.clampedPercent(percent),
            total: 100,
            resetDate: resetDate,
            unit: "%",
            subtitle: resetText.map { "Resets \(formatResetText($0))" } ?? "Legacy Grok credit meter"
        )
    }

    static func parseResetDate(
        iso: String?,
        text: String?,
        refreshedAt: String?,
        now: Date = Date()
    ) -> Date? {
        if let iso = GrokTextUtilities.firstNonEmpty(iso),
           let date = GrokTextUtilities.parseISODate(iso) {
            return date
        }

        guard let text = GrokTextUtilities.firstNonEmpty(text) else { return nil }
        let reference: Date
        if let refreshedAt, let parsedRefreshedAt = GrokTextUtilities.parseISODate(refreshedAt) {
            reference = parsedRefreshedAt
        } else {
            reference = now
        }
        return parsePacificResetText(text, reference: reference)
    }

    static func parsePercent(_ value: String?) -> Double? {
        guard var value = GrokTextUtilities.firstNonEmpty(value) else { return nil }
        value = value.replacingOccurrences(of: ",", with: "")
        guard let match = value.range(
            of: #"[<>]?\s*([0-9]+(?:\.[0-9]+)?)\s*%"#,
            options: .regularExpression
        ) else {
            return nil
        }
        let raw = String(value[match])
            .replacingOccurrences(of: "<", with: "")
            .replacingOccurrences(of: ">", with: "")
            .replacingOccurrences(of: "%", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return Double(raw)
    }

    private static func parsePacificResetText(_ value: String, reference: Date) -> Date? {
        let cleaned = formatResetText(value)
            .replacingOccurrences(
                of: #"(?i)^(next\s+reset|resets?)\s*:?\s*"#,
                with: "",
                options: .regularExpression
            )
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard let regex = try? NSRegularExpression(
            pattern: #"^([A-Za-z]+)\s+(\d{1,2}),?\s+(\d{1,2}):(\d{2})\s*(PT|PST|PDT)$"#,
            options: [.caseInsensitive]
        ) else {
            return nil
        }
        let nsRange = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
        guard let match = regex.firstMatch(in: cleaned, range: nsRange),
              match.numberOfRanges == 6,
              let monthRange = Range(match.range(at: 1), in: cleaned),
              let dayRange = Range(match.range(at: 2), in: cleaned),
              let hourRange = Range(match.range(at: 3), in: cleaned),
              let minuteRange = Range(match.range(at: 4), in: cleaned),
              let month = monthNumber(String(cleaned[monthRange])),
              let day = Int(cleaned[dayRange]),
              let hour = Int(cleaned[hourRange]),
              let minute = Int(cleaned[minuteRange]) else {
            return nil
        }

        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(identifier: "America/Los_Angeles") ?? .gmt
        let referenceYear = calendar.component(.year, from: reference)

        func makeDate(year: Int) -> Date? {
            var components = DateComponents()
            components.calendar = calendar
            components.timeZone = calendar.timeZone
            components.year = year
            components.month = month
            components.day = day
            components.hour = hour
            components.minute = minute
            return calendar.date(from: components)
        }

        guard var date = makeDate(year: referenceYear) else { return nil }
        if date <= reference.addingTimeInterval(-60 * 60),
           let nextYear = makeDate(year: referenceYear + 1) {
            date = nextYear
        }
        return date
    }

    private static func monthNumber(_ value: String) -> Int? {
        let key = value.prefix(3).lowercased()
        let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        guard let index = months.firstIndex(of: String(key)) else { return nil }
        return index + 1
    }

    private static func formatResetText(_ value: String) -> String {
        value
            .replacingOccurrences(
                of: #"([A-Za-z])(\d)"#,
                with: "$1 $2",
                options: .regularExpression
            )
            .replacingOccurrences(
                of: #"(\d)([A-Za-z]{2,})"#,
                with: "$1 $2",
                options: .regularExpression
            )
            .replacingOccurrences(
                of: #",(?=\S)"#,
                with: ", ",
                options: .regularExpression
            )
            .replacingOccurrences(
                of: #"\s+"#,
                with: " ",
                options: .regularExpression
            )
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private static func firstFinite(_ values: Double?...) -> Double? {
        for value in values {
            guard let value, value.isFinite else { continue }
            return value
        }
        return nil
    }

}

