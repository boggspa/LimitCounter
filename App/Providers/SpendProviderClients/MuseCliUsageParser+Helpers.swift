import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - MuseCliUsageParser

/// Parses the `/usage` screen of the Muse TUI.
///
/// The TUI paints with cursor positioning rather than spaces, so a partial
/// redraw arrives as `Subscription·MuseCodeHighUsageCurrent14%used·Resets…`
/// while a full redraw keeps the spacing. Every match therefore runs against
/// the *whitespace-stripped* text, which is identical in both cases.
nonisolated extension MuseCliUsageParser {

    /// ESC is embedded as a Swift escape rather than a regex escape: ICU
    /// understands `\\uHHHH` but not Swift's `\\u{...}`, and a literal control
    /// byte in source would be invisible to the next reader.
    static let escape = "\u{001B}"
    static func clampedPercent(_ value: Double?) -> Double? {
        guard let value, (0...100).contains(value) else { return nil }
        return value
    }
    /// `Subscription·MuseCodeHighUsageCurrent14%used` → "Muse Code High Usage".
    /// Whitespace is already gone, so the CamelCase run is re-spaced.
    static func planName(in text: String) -> String? {
        // Bounded gap: an unbounded lazy group could bridge the label of one
        // painted frame to the meters of the next.
        guard let raw = capture(
            pattern: #"subscription[·•]?(.{1,48}?)current\d+(?:\.\d+)?%used"#,
            group: 1,
            in: text
        ), !raw.isEmpty else {
            return nil
        }
        let spaced = raw.replacingOccurrences(
            of: #"(?<=[a-z0-9])(?=[A-Z])"#,
            with: " ",
            options: .regularExpression
        )
        let trimmed = spaced.trimmingCharacters(in: CharacterSet(charactersIn: " ·•-"))
        return trimmed.isEmpty ? nil : trimmed
    }
    static func weeklyResetDate(
        in text: String,
        now: Date,
        calendar: Calendar
    ) -> Date? {
        let block = #"weekly\d+(?:\.\d+)?%used[·•]?resets"#
        guard let month = capture(pattern: block + #"([a-z]{3})[a-z]*\d{1,2}"#, group: 1, in: text),
              let monthNumber = monthNumber(month),
              let day = capture(pattern: block + #"[a-z]{3}[a-z]*(\d{1,2})"#, group: 1, in: text)
                  .flatMap(Int.init) else {
            // No date component: fall back to the next occurrence of the time.
            guard let clock = capture(pattern: block + #"at(\d{1,2}:\d{2})"#, group: 1, in: text) else {
                return nil
            }
            return nextOccurrence(
                clock: clock,
                meridiem: capture(pattern: block + #"at\d{1,2}:\d{2}(am|pm)"#, group: 1, in: text),
                now: now,
                calendar: calendar
            )
        }

        let clock = capture(pattern: block + #"[a-z]{3}[a-z]*\d{1,2}at(\d{1,2}:\d{2})"#, group: 1, in: text)
        let meridiem = capture(
            pattern: block + #"[a-z]{3}[a-z]*\d{1,2}at\d{1,2}:\d{2}(am|pm)"#,
            group: 1,
            in: text
        )
        let time = clockComponents(clock, meridiem: meridiem)

        var components = DateComponents()
        components.month = monthNumber
        components.day = day
        components.hour = time.hour
        components.minute = time.minute
        components.second = 0

        // The CLI prints no year: choose the nearest candidate that has not
        // already passed by more than a day, so a December→January weekly
        // reset rolls forward correctly.
        let nowYear = calendar.component(.year, from: now)
        let tolerance = now.addingTimeInterval(-24 * 60 * 60)
        for candidateYear in [nowYear - 1, nowYear, nowYear + 1] {
            components.year = candidateYear
            if let candidate = calendar.date(from: components), candidate >= tolerance {
                return candidate
            }
        }
        return nil
    }
    /// The next time the clock reads `clock` — today if still ahead, else tomorrow.
    static func nextOccurrence(
        clock: String,
        meridiem: String?,
        now: Date,
        calendar: Calendar
    ) -> Date? {
        let time = clockComponents(clock, meridiem: meridiem)
        guard let today = calendar.date(
            bySettingHour: time.hour,
            minute: time.minute,
            second: 0,
            of: now
        ) else {
            return nil
        }
        if today > now { return today }
        return calendar.date(byAdding: .day, value: 1, to: today)
    }
    static func clockComponents(
        _ clock: String?,
        meridiem: String?
    ) -> (hour: Int, minute: Int) {
        let parts = (clock ?? "").split(separator: ":")
        var hour = parts.first.flatMap { Int($0) } ?? 0
        let minute = parts.count > 1 ? (Int(parts[1]) ?? 0) : 0
        switch meridiem?.lowercased() {
        case "pm": hour = hour == 12 ? 12 : hour + 12
        case "am": hour = hour == 12 ? 0 : hour
        default: break
        }
        return (min(max(hour, 0), 23), min(max(minute, 0), 59))
    }
    static func monthNumber(_ name: String) -> Int? {
        let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        guard let index = months.firstIndex(of: name.lowercased()) else { return nil }
        return index + 1
    }
}
