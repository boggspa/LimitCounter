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
nonisolated enum MuseCliUsageParser {
    /// ESC is embedded as a Swift escape rather than a regex escape: ICU
    /// understands `\\uHHHH` but not Swift's `\\u{...}`, and a literal control
    /// byte in source would be invisible to the next reader.
    private static let escape = "\u{001B}"

    static func stripANSI(_ text: String) -> String {
        var result = text
        for pattern in [
            "\(escape)\\][^\u{0007}\u{001B}]*(\u{0007}|\(escape)\\\\)",  // OSC
            "\(escape)P[\\s\\S]*?\(escape)\\\\",                          // DCS
            "\(escape)\\[[0-9;?<>=]*[ -/]*[@-~]",                       // CSI
            "\(escape)[()][0-9A-B]",                                    // charset
            "\(escape)[=>NOM78]"                                        // single-char
        ] {
            result = result.replacingOccurrences(
                of: pattern,
                with: "",
                options: .regularExpression
            )
        }
        return result
    }

    /// ANSI-stripped and whitespace-free, the form every pattern matches on.
    static func compacted(_ rawText: String) -> String {
        stripANSI(rawText).replacingOccurrences(
            of: #"\s+"#,
            with: "",
            options: .regularExpression
        )
    }

    /// True once the weekly meter has painted, i.e. the screen is complete
    /// enough to parse. The probe stops reading at this point.
    static func hasSubscriptionScreen(_ compacted: String) -> Bool {
        firstMatch(pattern: #"weekly\d+(?:\.\d+)?%used"#, in: compacted) != nil
    }

    static func parse(
        rawText: String,
        now: Date,
        calendar: Calendar = .current
    ) -> MuseCliSubscriptionReading? {
        parse(compacted: compacted(rawText), now: now, calendar: calendar)
    }

    static func parse(
        compacted text: String,
        now: Date,
        calendar: Calendar = .current
    ) -> MuseCliSubscriptionReading? {
        guard !text.isEmpty else { return nil }

        let currentPercent = capture(
            pattern: #"current(\d+(?:\.\d+)?)%used"#,
            group: 1,
            in: text
        ).flatMap(Double.init)
        let weeklyPercent = capture(
            pattern: #"weekly(\d+(?:\.\d+)?)%used"#,
            group: 1,
            in: text
        ).flatMap(Double.init)

        guard currentPercent != nil || weeklyPercent != nil else { return nil }

        // "Current 14% used · Resets at 9:18 PM" — a clock time only, so the
        // reset is the next occurrence of that time.
        let currentReset = capture(
            pattern: #"current\d+(?:\.\d+)?%used[·•]?resetsat(\d{1,2}:\d{2})(am|pm)?"#,
            group: 1,
            in: text
        ).flatMap { clock in
            nextOccurrence(
                clock: clock,
                meridiem: capture(
                    pattern: #"current\d+(?:\.\d+)?%used[·•]?resetsat\d{1,2}:\d{2}(am|pm)"#,
                    group: 1,
                    in: text
                ),
                now: now,
                calendar: calendar
            )
        }

        // "Weekly 30% used · Resets Sep 7 at 1:00 AM" — month/day plus a time.
        let weeklyReset = weeklyResetDate(in: text, now: now, calendar: calendar)

        let reading = MuseCliSubscriptionReading(
            planName: planName(in: text),
            currentUsedPercent: clampedPercent(currentPercent),
            currentResetAt: currentReset,
            weeklyUsedPercent: clampedPercent(weeklyPercent),
            weeklyResetAt: weeklyReset
        )
        return reading.isEmpty ? nil : reading
    }

    private static func clampedPercent(_ value: Double?) -> Double? {
        guard let value, (0...100).contains(value) else { return nil }
        return value
    }

    /// `Subscription·MuseCodeHighUsageCurrent14%used` → "Muse Code High Usage".
    /// Whitespace is already gone, so the CamelCase run is re-spaced.
    private static func planName(in text: String) -> String? {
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

    private static func weeklyResetDate(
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
    private static func nextOccurrence(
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

    private static func clockComponents(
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

    private static func monthNumber(_ name: String) -> Int? {
        let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        guard let index = months.firstIndex(of: name.lowercased()) else { return nil }
        return index + 1
    }

    /// Returns the capture from the **last** match, not the first.
    ///
    /// The probe accumulates every frame the TUI paints, so the buffer holds a
    /// history of renders. The final match is the most recently painted — and
    /// taking the first would both report stale percentages and let a lazy
    /// group span two frames.
    private static func capture(pattern: String, group: Int, in text: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        let matches = regex.matches(in: text, options: [], range: range)
        guard let match = matches.last,
              match.numberOfRanges > group,
              let captured = Range(match.range(at: group), in: text) else {
            return nil
        }
        return String(text[captured])
    }

    private static func firstMatch(pattern: String, in text: String) -> String? {
        capture(pattern: pattern, group: 0, in: text)
    }
}

