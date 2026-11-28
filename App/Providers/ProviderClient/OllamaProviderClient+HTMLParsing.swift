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

    func extractSections(from html: String) -> (session: String?, weekly: String?, included: String?, monthly: String?) {
        let sessionRange = rangeOfUsageHeading("Session usage", in: html)
        let weeklyRange = rangeOfUsageHeading("Weekly usage", in: html)
        let includedRange = rangeOfUsageHeading("Included usage", in: html)
            ?? rangeOfUsageHeading("Free usage", in: html)
        let monthlyRange = rangeOfUsageHeading("Monthly usage", in: html)

        func forwardChunk(from start: String.Index) -> String {
            var end = html.index(start, offsetBy: min(1000, html.distance(from: start, to: html.endIndex)))
            if let modelsRange = html.range(of: "Models used", options: .caseInsensitive, range: start..<html.endIndex) {
                end = min(end, modelsRange.lowerBound)
            }
            return String(html[start..<end])
        }

        var sessionChunk: String? = nil
        var weeklyChunk: String? = nil
        var includedChunk: String? = nil
        var monthlyChunk: String? = nil

        if let sRange = sessionRange {
            if let wRange = weeklyRange, wRange.lowerBound > sRange.lowerBound {
                sessionChunk = String(html[sRange.lowerBound..<wRange.lowerBound])
            } else {
                sessionChunk = forwardChunk(from: sRange.lowerBound)
            }
        }

        if let wRange = weeklyRange {
            weeklyChunk = forwardChunk(from: wRange.lowerBound)
        }

        if let iRange = includedRange {
            includedChunk = forwardChunk(from: iRange.lowerBound)
        }
        if let mRange = monthlyRange {
            monthlyChunk = forwardChunk(from: mRange.lowerBound)
        }
        return (sessionChunk, weeklyChunk, includedChunk, monthlyChunk)
    }

    func looksLikeSignedInOllamaSettings(_ html: String) -> Bool {
        html.localizedCaseInsensitiveContains("Session usage")
            || html.localizedCaseInsensitiveContains("Weekly usage")
            || html.localizedCaseInsensitiveContains("Included usage")
            || html.localizedCaseInsensitiveContains("Monthly usage")
            || rangeOfUsageHeading("Free usage", in: html) != nil
    }

    func extractOllamaPlanName(from html: String, renderedText: String) -> String? {
        let source = renderedText.isEmpty ? html : renderedText
        guard let groups = firstMatchGroups(
            in: source,
            pattern: #"(?:Included usage|Cloud usage)\s+(Free|Pro|Plus|Max|Team|Enterprise)\b"#
        ), let name = groups.first else {
            return nil
        }
        return name
    }

    /// Headings like "Free usage" also appear inside sentences ("Free usage credits").
    /// Only treat a match as a meter landmark when it is not the prefix of a longer phrase.
    func rangeOfUsageHeading(_ heading: String, in html: String) -> Range<String.Index>? {
        var searchStart = html.startIndex
        while searchStart < html.endIndex {
            guard let range = html.range(of: heading, options: .caseInsensitive, range: searchStart..<html.endIndex) else {
                return nil
            }
            if isStandaloneUsageHeading(after: range.upperBound, in: html) {
                return range
            }
            searchStart = range.upperBound
        }
        return nil
    }

    func isStandaloneUsageHeading(after: String.Index, in html: String) -> Bool {
        var idx = after
        while idx < html.endIndex, html[idx].isWhitespace {
            html.formIndex(after: &idx)
        }
        guard idx < html.endIndex else { return true }
        let ch = html[idx]
        if ch == "<" || ch == "%" || ch.isNumber || ch == "." || ch == ":" {
            return true
        }
        if ch.isLetter {
            return false
        }
        return true
    }

    func normalizedRenderedText(from html: String) -> String {
        var text = html
        for pattern in [#"<!--[\s\S]*?-->"#, #"<[^>]+>"#] {
            guard let regex = try? NSRegularExpression(pattern: pattern) else { continue }
            let range = NSRange(text.startIndex..<text.endIndex, in: text)
            text = regex.stringByReplacingMatches(in: text, range: range, withTemplate: " ")
        }
        text = text
            .replacingOccurrences(of: "&nbsp;", with: " ")
            .replacingOccurrences(of: "&middot;", with: " ")
        guard let whitespace = try? NSRegularExpression(pattern: #"\s+"#) else {
            return text.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return whitespace.stringByReplacingMatches(in: text, range: range, withTemplate: " ")
            .trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
