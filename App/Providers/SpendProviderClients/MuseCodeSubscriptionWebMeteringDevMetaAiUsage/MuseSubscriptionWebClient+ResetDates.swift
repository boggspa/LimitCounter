import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - MuseSubscriptionWebReading (extension)

extension MuseSubscriptionWebClient {
    /// Parses "Resets 7 Sep at 01:00" style labels (also "Sep 7", 12-hour
    /// clocks, "today"/"tomorrow", and "in N days"). The console renders the
    /// reset in local time without a year, so the year is inferred as the
    /// nearest occurrence that is not far in the past.
    static func resetDate(
        in block: String,
        now: Date,
        calendar: Calendar = .current,
        allowClockOnly: Bool = true
    ) -> Date? {
        if let dayFirst = matchGroups(
            pattern: "Resets\\s+(?:on\\s+)?(\\d{1,2})(?:st|nd|rd|th)?\\s+([A-Za-z]{3,9})\\.?(?:\\s+(\\d{4}))?(?:\\s+at\\s+(\\d{1,2}):(\\d{2})(?:\\s*([AaPp])\\.?[Mm]\\.?)?)?",
            in: block
        ), let month = monthNumber(dayFirst[2]) {
            return assembledResetDate(
                day: Int(dayFirst[1] ?? ""),
                month: month,
                year: Int(dayFirst[3] ?? ""),
                hour: Int(dayFirst[4] ?? ""),
                minute: Int(dayFirst[5] ?? ""),
                meridiem: dayFirst[6],
                now: now,
                calendar: calendar
            )
        }

        if let monthFirst = matchGroups(
            pattern: "Resets\\s+(?:on\\s+)?([A-Za-z]{3,9})\\.?\\s+(\\d{1,2})(?:st|nd|rd|th)?(?:,?\\s+(\\d{4}))?(?:\\s+at\\s+(\\d{1,2}):(\\d{2})(?:\\s*([AaPp])\\.?[Mm]\\.?)?)?",
            in: block
        ), let month = monthNumber(monthFirst[1]) {
            return assembledResetDate(
                day: Int(monthFirst[2] ?? ""),
                month: month,
                year: Int(monthFirst[3] ?? ""),
                hour: Int(monthFirst[4] ?? ""),
                minute: Int(monthFirst[5] ?? ""),
                meridiem: monthFirst[6],
                now: now,
                calendar: calendar
            )
        }

        if let relativeDay = matchGroups(
            pattern: "Resets\\s+(today|tomorrow)(?:\\s+at\\s+(\\d{1,2}):(\\d{2})(?:\\s*([AaPp])\\.?[Mm]\\.?)?)?",
            in: block
        ) {
            let dayOffset = relativeDay[1]?.lowercased() == "tomorrow" ? 1 : 0
            guard let base = calendar.date(byAdding: .day, value: dayOffset, to: calendar.startOfDay(for: now)) else {
                return nil
            }
            let hour = adjustedHour(Int(relativeDay[2] ?? ""), meridiem: relativeDay[4])
            return calendar.date(
                bySettingHour: hour ?? 0,
                minute: Int(relativeDay[3] ?? "") ?? 0,
                second: 0,
                of: base
            )
        }

        if let inDays = firstMatch(pattern: "Resets\\s+in\\s+(\\d+)\\s+day", in: block)
            .flatMap(Int.init) {
            return calendar.date(byAdding: .day, value: inDays, to: now)
        }

        // "Resets at 9:18 PM" — a bare clock time, used for the rolling
        // current-usage window. Resolve to the next time that clock reads.
        if allowClockOnly, let clockOnly = matchGroups(
            pattern: "Resets\\s+at\\s+(\\d{1,2}):(\\d{2})(?:\\s*([AaPp])\\.?[Mm]\\.?)?",
            in: block
        ), let hour = Int(clockOnly[1] ?? "") {
            let adjusted = adjustedHour(hour, meridiem: clockOnly[3]) ?? hour
            guard let today = calendar.date(
                bySettingHour: adjusted,
                minute: Int(clockOnly[2] ?? "") ?? 0,
                second: 0,
                of: now
            ) else {
                return nil
            }
            return today > now ? today : calendar.date(byAdding: .day, value: 1, to: today)
        }

        return nil
    }
    static func assembledResetDate(
        day: Int?,
        month: Int,
        year: Int?,
        hour: Int?,
        minute: Int?,
        meridiem: String?,
        now: Date,
        calendar: Calendar
    ) -> Date? {
        guard let day, (1...31).contains(day) else { return nil }
        var components = DateComponents()
        components.day = day
        components.month = month
        components.hour = adjustedHour(hour, meridiem: meridiem) ?? 0
        components.minute = minute ?? 0
        components.second = 0

        if let year {
            components.year = year
            return calendar.date(from: components)
        }

        // No explicit year: pick the nearest candidate that is not more than
        // two days in the past, so a slightly stale page reading survives while
        // a December "Resets 2 Jan" lands in the next year.
        let nowYear = calendar.component(.year, from: now)
        let pastTolerance = now.addingTimeInterval(-2 * 24 * 60 * 60)
        for candidateYear in [nowYear - 1, nowYear, nowYear + 1] {
            components.year = candidateYear
            if let candidate = calendar.date(from: components), candidate >= pastTolerance {
                return candidate
            }
        }
        return nil
    }
    static func adjustedHour(_ hour: Int?, meridiem: String?) -> Int? {
        guard let hour else { return nil }
        guard let meridiem = meridiem?.lowercased() else { return hour }
        if meridiem == "p" { return hour == 12 ? 12 : hour + 12 }
        return hour == 12 ? 0 : hour
    }
    static func monthNumber(_ name: String?) -> Int? {
        guard let prefix = name?.lowercased().prefix(3), prefix.count == 3 else { return nil }
        let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        guard let index = months.firstIndex(of: String(prefix)) else { return nil }
        return index + 1
    }
}
