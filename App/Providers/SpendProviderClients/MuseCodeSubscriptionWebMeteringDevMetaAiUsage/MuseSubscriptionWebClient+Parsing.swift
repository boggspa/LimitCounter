import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - MuseSubscriptionWebReading (extension)

extension MuseSubscriptionWebClient {
    static func parse(html: String, now: Date, calendar: Calendar = .current) -> MuseSubscriptionWebReading? {
        parse(
            renderedText: MistralWebSubscriptionClient.normalizedRenderedText(from: html),
            payloadText: MistralWebSubscriptionClient.normalizedScriptPayloadText(from: html),
            now: now,
            calendar: calendar
        )
    }
    /// Entry point for already-rendered `document.body.innerText` (used by the
    /// import sheet and the hidden rendered reader).
    static func parse(renderedText: String, now: Date, calendar: Calendar = .current) -> MuseSubscriptionWebReading? {
        parse(
            renderedText: MistralWebSubscriptionClient.normalizedRenderedText(from: renderedText),
            payloadText: "",
            now: now,
            calendar: calendar
        )
    }
    static func parse(
        renderedText: String,
        payloadText: String,
        now: Date,
        calendar: Calendar = .current
    ) -> MuseSubscriptionWebReading? {
        for text in [renderedText, payloadText] where !text.isEmpty {
            if let reading = parseText(text, now: now, calendar: calendar) {
                return reading
            }
        }
        return nil
    }
    static func parseText(
        _ text: String,
        now: Date,
        calendar: Calendar
    ) -> MuseSubscriptionWebReading? {
        // A signed-out console renders a login form and no meters.
        let hasMeterLabels = text.range(of: "Current usage", options: .caseInsensitive) != nil
            || text.range(of: "Weekly limit", options: .caseInsensitive) != nil
        guard hasMeterLabels else { return nil }

        let currentUsedPercent = labeledUsedPercent(
            label: "Current usage",
            stops: ["Weekly limit", "Pay as you go"],
            in: text
        )
        let currentBlock = labeledBlock(
            label: "Current usage",
            stops: ["Weekly limit", "Pay as you go"],
            in: text
        )
        let currentResetAt = currentBlock.flatMap {
            resetDate(in: $0, now: now, calendar: calendar)
        }
        let weeklyBlock = labeledBlock(
            label: "Weekly limit",
            stops: ["Current usage", "Pay as you go"],
            in: text
        )
        let weeklyUsedPercent = weeklyBlock.flatMap { usedPercent(in: $0) }
            ?? labeledUsedPercent(label: "Weekly limit", stops: ["Current usage", "Pay as you go"], in: text)
        // The whole-page fallback must not pick up the current window's bare
        // clock time and present it as the weekly reset.
        let weeklyResetAt = weeklyBlock.flatMap {
            resetDate(in: $0, now: now, calendar: calendar)
        } ?? resetDate(in: text, now: now, calendar: calendar, allowClockOnly: false)

        let reading = MuseSubscriptionWebReading(
            planName: subscriptionPlanName(in: text),
            currentUsedPercent: currentUsedPercent,
            currentResetAt: currentResetAt,
            weeklyUsedPercent: weeklyUsedPercent,
            weeklyResetAt: weeklyResetAt
        )
        return reading.isEmpty ? nil : reading
    }
    /// The block of text following `label`, truncated at the earliest `stop`
    /// label so one card's values never bleed into the next card's parse.
    static func labeledBlock(label: String, stops: [String], in text: String) -> String? {
        guard let labelRange = text.range(of: label, options: .caseInsensitive) else { return nil }
        let blockStart = labelRange.upperBound
        var blockEnd = text.index(blockStart, offsetBy: 240, limitedBy: text.endIndex) ?? text.endIndex
        for stop in stops {
            if let stopRange = text.range(of: stop, options: .caseInsensitive, range: blockStart..<blockEnd) {
                blockEnd = stopRange.lowerBound
            }
        }
        return String(text[blockStart..<blockEnd])
    }
    static func labeledUsedPercent(label: String, stops: [String], in text: String) -> Double? {
        if let block = labeledBlock(label: label, stops: stops, in: text),
           let percent = usedPercent(in: block) {
            return percent
        }
        // Some DOM orders render the value element before its label; scan a
        // short window backwards as a fallback.
        guard let labelRange = text.range(of: label, options: .caseInsensitive) else { return nil }
        let backStart = text.index(labelRange.lowerBound, offsetBy: -80, limitedBy: text.startIndex)
            ?? text.startIndex
        return usedPercent(in: String(text[backStart..<labelRange.lowerBound]), requireUsedSuffix: true)
    }
    static func usedPercent(in block: String, requireUsedSuffix: Bool = false) -> Double? {
        let candidate = firstMatch(pattern: "(\\d+(?:\\.\\d+)?)\\s*%\\s*used", in: block)
            ?? (requireUsedSuffix ? nil : firstMatch(pattern: "(\\d+(?:\\.\\d+)?)\\s*%", in: block))
        guard let value = candidate.flatMap(Double.init), (0...100).contains(value) else { return nil }
        return value
    }
    static func subscriptionPlanName(in text: String) -> String? {
        // Upstream normalization collapses all whitespace, so the page heading
        // ("Usage") and the plan title share one line. Anchor on the product
        // name first so page chrome cannot leak into the captured plan.
        var candidate = firstMatch(
            pattern: "\\b(Muse(?:\\s+[A-Za-z0-9+.-]+){0,5})\\s+subscription\\b",
            in: text
        )
        if candidate == nil {
            candidate = firstMatch(
                pattern: "\\b([A-Z][A-Za-z0-9+.-]*(?:\\s+[A-Za-z0-9+.-]+){0,5}?)\\s+subscription\\b",
                in: text
            )
        }
        guard let candidate else { return nil }

        var words = candidate
            .split(separator: " ")
            .map(String.init)
        let chromeTokens: Set<String> = ["usage", "billing", "dashboard", "overview", "your"]
        while let first = words.first, chromeTokens.contains(first.lowercased()) {
            words.removeFirst()
        }
        let name = words.joined(separator: " ")
        guard !name.isEmpty, name.count <= 48 else { return nil }
        return name
    }
    static func firstMatch(pattern: String, in text: String) -> String? {
        matchGroups(pattern: pattern, in: text)?[1]
    }
    /// 1-indexed capture groups of the first match; nil entries for
    /// unmatched optional groups. Index 0 is unused.
    static func matchGroups(pattern: String, in text: String) -> [String?]? {
        guard !text.isEmpty,
              let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range) else { return nil }
        var groups: [String?] = [nil]
        for index in 1..<match.numberOfRanges {
            if let captureRange = Range(match.range(at: index), in: text) {
                groups.append(String(text[captureRange]))
            } else {
                groups.append(nil)
            }
        }
        return groups
    }
}
