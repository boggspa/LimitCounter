import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - OllamaProviderClient (extension)

extension OllamaProviderClient {

    func parseWeeklyLimitBanner(in usageRegion: String, now: Date) -> WeeklyLimitBanner? {
        var resumeDate: Date? = nil
        var resumeIsMultiDay = false
        if let groups = firstMatchGroups(in: usageRegion, pattern: #"[Ss]essions?\s+resume\s+in\s+([0-9]+)\s*(days?|d\b|hours?|hrs?|h\b)"#),
           groups.count == 2,
           let value = Double(groups[0]) {
            let interval = value * (groups[1].lowercased().hasPrefix("d") ? 86_400 : 3_600)
            resumeDate = now.addingTimeInterval(interval)
            resumeIsMultiDay = interval >= 86_400
        }
        if usageRegion.localizedCaseInsensitiveContains("Weekly limit reached") {
            return WeeklyLimitBanner(resumeDate: resumeDate)
        }
        // A "session" that resumes in a day or more is the weekly block; the
        // real session window is a 5-hour slide.
        return resumeIsMultiDay ? WeeklyLimitBanner(resumeDate: resumeDate) : nil
    }

    func removingWeeklyBannerPhrases(from chunk: String) -> String {
        var cleaned = chunk
        for pattern in [
            #"[Ww]eekly\s+limit\s+reached"#,
            #"[Ss]essions?\s+resume\s+in\s+[0-9]+\s*(?:days?|d\b|hours?|hrs?|h\b)"#
        ] {
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { continue }
            let range = NSRange(cleaned.startIndex..<cleaned.endIndex, in: cleaned)
            cleaned = regex.stringByReplacingMatches(in: cleaned, options: [], range: range, withTemplate: "")
        }
        return cleaned
    }

    /// Parses a dollar-denominated monthly budget such as "$0 of $60 used"
    /// (with optional thousands separators) plus an optional reset countdown.
    func parseMonthlyDollarMetric(from chunk: String, now: Date) -> ExtractedDollarMetric? {
        guard let groups = firstMatchGroups(
            in: chunk,
            pattern: #"\$([0-9][0-9,.]*)\s*of\s*\$([0-9][0-9,.]*)"#
        ),
        groups.count == 2,
        let used = Double(groups[0].replacingOccurrences(of: ",", with: "")),
        let total = Double(groups[1].replacingOccurrences(of: ",", with: "")),
        total > 0,
        used >= 0
        else {
            return nil
        }

        let countdown = parseResetCountdown(in: chunk, now: now)
        return ExtractedDollarMetric(
            used: min(used, total),
            total: total,
            resetDate: countdown.date,
            resetDescription: countdown.description
        )
    }

    /// Extracts a relative reset countdown ("Resets in 3 days") into an
    /// absolute date and the compact subtitle the meter displays.
    func parseResetCountdown(in chunk: String, now: Date) -> (date: Date?, description: String?) {
        var resetDate: Date? = nil
        var resetDesc: String? = nil

        if let resumeMatch = firstMatch(in: chunk, pattern: #"(?:[Ss]essions?\s+resume\s+in\s+([0-9]+)\s*(?:days?|d))"#) {
            if let days = Double(resumeMatch) {
                resetDate = now.addingTimeInterval(days * 86400)
                resetDesc = "Resumes in \(Int(days))d"
            }
        } else if let resumeMatch = firstMatch(in: chunk, pattern: #"(?:[Ss]essions?\s+resume\s+in\s+([0-9]+)\s*(?:hours?|hrs?|h))"#) {
            if let hours = Double(resumeMatch) {
                resetDate = now.addingTimeInterval(hours * 3600)
                resetDesc = "Resumes in \(Int(hours))h"
            }
        } else if let resetMatch = firstMatch(in: chunk, pattern: #"(?:[Rr]esets?\s+in\s+([0-9]+)\s*(?:minutes?|mins?|m\b))"#) {
            if let minutes = Double(resetMatch) {
                resetDate = now.addingTimeInterval(minutes * 60)
                resetDesc = "Resets in \(Int(minutes))m"
            }
        } else if let resetMatch = firstMatch(in: chunk, pattern: #"(?:[Rr]esets?\s+in\s+([0-9]+)\s*(?:hours?|hrs?|h))"#) {
            if let hours = Double(resetMatch) {
                resetDate = now.addingTimeInterval(hours * 3600)
                resetDesc = "Resets in \(Int(hours))h"
            }
        } else if let resetMatch = firstMatch(in: chunk, pattern: #"(?:[Rr]esets?\s+in\s+([0-9]+)\s*(?:weeks?|w\b))"#) {
            if let weeks = Double(resetMatch) {
                resetDate = now.addingTimeInterval(weeks * 7 * 86400)
                resetDesc = "Resets in \(Int(weeks))w"
            }
        } else if let resetMatch = firstMatch(in: chunk, pattern: #"(?:[Rr]esets?\s+in\s+([0-9]+)\s*(?:days?|d))"#) {
            if let days = Double(resetMatch) {
                resetDate = now.addingTimeInterval(days * 86400)
                resetDesc = "Resets in \(Int(days))d"
            }
        }

        return (resetDate, resetDesc)
    }

    func parseMetricFromChunk(_ chunk: String, isWeekly: Bool, now: Date) -> ExtractedMetric? {
        var percent: Double? = nil

        if isWeekly && (chunk.localizedCaseInsensitiveContains("Limit reached") || chunk.localizedCaseInsensitiveContains("100% used")) {
            percent = 100.0
        } else if let ariaNow = firstMatch(in: chunk, pattern: #"aria-valuenow="([0-9]+(?:\.[0-9]+)?)""#) {
            percent = Double(ariaNow)
        } else if let ariaMatch = firstMatch(in: chunk, pattern: #"aria-label="[^"]*?([0-9]+(?:\.[0-9]+)?)\s*%[^"]*""#) {
            percent = Double(ariaMatch)
        } else if let widthStr = firstMatch(in: chunk, pattern: #"(?<![-\w])width:\s*([0-9]+(?:\.[0-9]+)?)\s*%"#) {
            percent = Double(widthStr)
        } else if let pctStr = firstMatch(in: chunk, pattern: #"([0-9]+(?:\.[0-9]+)?)\s*%\s*used"#) {
            percent = Double(pctStr)
        } else if let pctStr = firstMatch(in: String(chunk.prefix(300)), pattern: #"(?<=[>\s])([0-9]+(?:\.[0-9]+)?)\s*%"#) {
            // Last resort: a bare percentage, and only near the usage heading
            // the chunk starts with — never from deep, unrelated markup.
            percent = Double(pctStr)
        }

        guard let percent else { return nil }

        let countdown = parseResetCountdown(in: chunk, now: now)

        return ExtractedMetric(
            percent: min(max(percent, 0), 100),
            resetDate: countdown.date,
            resetDescription: countdown.description
        )
    }

    func firstMatch(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: nsRange) else {
            return nil
        }
        if match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: text) {
            return String(text[range])
        } else if let range = Range(match.range(at: 0), in: text) {
            return String(text[range])
        }
        return nil
    }

    func firstMatchGroups(in text: String, pattern: String) -> [String]? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: nsRange) else {
            return nil
        }
        var groups: [String] = []
        for index in 1..<match.numberOfRanges {
            guard let range = Range(match.range(at: index), in: text) else { return nil }
            groups.append(String(text[range]))
        }
        return groups
    }
}
