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







    /// Returns the capture from the **last** match, not the first.
    ///
    /// The probe accumulates every frame the TUI paints, so the buffer holds a
    /// history of renders. The final match is the most recently painted — and
    /// taking the first would both report stale percentages and let a lazy
    /// group span two frames.
    static func capture(pattern: String, group: Int, in text: String) -> String? {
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

