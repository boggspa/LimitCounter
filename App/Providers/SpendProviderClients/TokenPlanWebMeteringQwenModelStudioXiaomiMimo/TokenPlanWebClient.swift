import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - TokenPlanWebClient

/// Fetches and renders a token-plan console page with the imported browser
/// session, then parses the visible quota meter. Qwen and MiMo are client-side
/// applications: a plain URLSession request only receives their JavaScript
/// shell and cannot see the values shown in the browser.
/// The rendered path also preserves WebKit local-storage authentication.
public struct TokenPlanWebClient: Sendable {
    public let baseURL: URL
    public let resetDatePolicy: TokenPlanResetDatePolicy

    public init(
        baseURL: URL,
        resetDatePolicy: TokenPlanResetDatePolicy = .planEndFallback
    ) {
        self.baseURL = baseURL
        self.resetDatePolicy = resetDatePolicy
    }

    public func fetch(cookieHeader: String) async -> TokenPlanWebReading? {
        guard !cookieHeader.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        #if os(macOS)
        return await TokenPlanRenderedPageReader.read(
            url: baseURL,
            cookieHeader: cookieHeader,
            resetDatePolicy: resetDatePolicy
        )
        #else
        var request = URLRequest(url: baseURL, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Safari/537.36",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")

        // Cookie-inert session: console pages rotate session cookies via
        // Set-Cookie, and the shared cookie jar would override the imported
        // Keychain header on every fetch after the first.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        guard let (data, response) = try? await session.data(for: request),
              let httpResponse = response as? HTTPURLResponse,
              (200...299).contains(httpResponse.statusCode),
              let html = String(data: data, encoding: .utf8) else {
            return nil
        }

        return Self.parse(html: html, resetDatePolicy: resetDatePolicy)
        #endif
    }

    // MARK: Parsing

    static func parse(
        html: String,
        resetDatePolicy: TokenPlanResetDatePolicy = .planEndFallback
    ) -> TokenPlanWebReading? {
        let renderedText = MistralWebSubscriptionClient.normalizedRenderedText(from: html)
        let payloadText = MistralWebSubscriptionClient.normalizedScriptPayloadText(from: html)

        return parse(
            renderedText: renderedText,
            payloadText: payloadText,
            resetDatePolicy: resetDatePolicy
        )
    }

    static func parse(renderedText: String) -> TokenPlanWebReading? {
        return parse(
            renderedText: MistralWebSubscriptionClient.normalizedRenderedText(from: renderedText),
            payloadText: "",
            resetDatePolicy: .planEndFallback
        )
    }

    static func parseQwen(renderedText: String) -> TokenPlanWebReading? {
        return parse(
            renderedText: MistralWebSubscriptionClient.normalizedRenderedText(from: renderedText),
            payloadText: "",
            resetDatePolicy: .usageResetOnly
        )
    }

    private static func parse(
        renderedText: String,
        payloadText: String,
        resetDatePolicy: TokenPlanResetDatePolicy
    ) -> TokenPlanWebReading? {
        let quotaUsedPercent = firstMatch(pattern: "(\\d+(?:\\.\\d+)?)\\s*%\\s*Used", in: renderedText)
            .flatMap { Double($0) }
            ?? firstMatch(pattern: "(\\d+(?:\\.\\d+)?)\\s*%\\s*Used", in: payloadText).flatMap { Double($0) }
            ?? firstMatch(pattern: "Used[^0-9%]{0,40}(\\d+(?:\\.\\d+)?)\\s*%", in: renderedText).flatMap { Double($0) }
            ?? firstMatch(pattern: "Used[^0-9%]{0,40}(\\d+(?:\\.\\d+)?)\\s*%", in: payloadText).flatMap { Double($0) }
            ?? firstMatch(pattern: Self.percentAfterResetRowPattern, in: renderedText).flatMap { Double($0) }
            ?? firstMatch(pattern: Self.percentAfterResetRowPattern, in: payloadText).flatMap { Double($0) }
        let remainingDays = firstMatch(pattern: "Remaining\\s*Days?\\s*:?\\s*(\\d+)", in: renderedText)
            .flatMap { Int($0) }
            ?? firstMatch(pattern: "Remaining\\s*Days?\\s*:?\\s*(\\d+)", in: payloadText).flatMap { Int($0) }
        let planName = planName(in: renderedText) ?? planName(in: payloadText)
        let periodEnd = periodEnd(in: renderedText, resetDatePolicy: resetDatePolicy)
            ?? periodEnd(in: payloadText, resetDatePolicy: resetDatePolicy)
        let resetAvailableCount = resetAvailableCount(in: renderedText)
            ?? resetAvailableCount(in: payloadText)
        let meterPeriod = meterPeriod(in: renderedText)

        let reading = TokenPlanWebReading(
            quotaUsedPercent: quotaUsedPercent.flatMap { (0...100).contains($0) ? $0 : nil },
            planName: planName,
            remainingDays: remainingDays,
            periodEnd: periodEnd,
            resetAvailableCount: resetAvailableCount,
            meterPeriod: meterPeriod
        )
        return reading.isEmpty ? nil : reading
    }

    /// Model Studio's Plan Quota card shows the banked resets beside its
    /// Reset button — "Reset ⓘ 1 available". The gap allows the icon and a
    /// line break but not a percent sign, so the meter's own "Will reset at
    /// … 100%" row can never supply the number.
    static func resetAvailableCount(in text: String) -> Int? {
        firstMatch(pattern: #"\bReset\b[^%]{0,40}?(\d{1,2})\s*available"#, in: text)
            .flatMap(Int.init)
    }

    /// Reads the period from the meter's own heading.
    ///
    /// Only the rendered text is consulted, never the script payload. The
    /// payload carries the console's whole i18n table, which names both meters,
    /// so it could only ever answer "monthly" and would drown out the heading
    /// actually on screen.
    static func meterPeriod(in text: String) -> TokenPlanMeterPeriod? {
        // The heading that owns the reset row is authoritative; see below.
        if let anchored = anchoredMeterPeriod(in: text) { return anchored }
        // Otherwise fall back to any heading, monthly first. Monthly is the
        // current Standard plan, and a false monthly is the cheap mistake: a
        // false *weekly* also narrows the accepted reset window to eight days
        // and silently drops a monthly boundary.
        if anyMatch(monthlyHeadingRegexes, in: text) { return .monthly }
        if anyMatch(weeklyHeadingRegexes, in: text) { return .weekly }
        return nil
    }

    /// The period named by the heading immediately before the meter's reset row.
    ///
    /// `normalizedRenderedText` flattens the whole card onto a single line, so
    /// proximity proves nothing on its own — after flattening, every word is
    /// next to every other and a "Billing Month" row three blocks up sits
    /// directly beside an "Usage Statistics" heading. Order still proves
    /// something, though: the heading is the last thing before "Will reset at",
    /// and this pattern has to reach that row crossing nothing but whitespace,
    /// so an earlier "Month" cannot claim it and the word that can is the one
    /// the meter is actually wearing.
    private static func anchoredMeterPeriod(in text: String) -> TokenPlanMeterPeriod? {
        guard let heading = firstMatch(pattern: anchoredPeriodPattern, in: text) else { return nil }
        return heading.lowercased().hasPrefix("month") ? .monthly : .weekly
    }

    private static let anchoredPeriodPattern =
        "(Month(?:ly)?|(?:7|Seven)[\\s-]*Days?|Week(?:ly)?|30[\\s-]*Days?)"
        + "\\s*(?:Usage|Used|Quota|Limit|Allowance)?\\s*Will\\s+reset\\s+at"

    /// The meter's heading, which is the only text on the Plan Quota card that
    /// names its period — the reset row, the progress bar and the percent are
    /// identical for both.
    ///
    /// These are the fallback for a card whose reset row did not render. The
    /// noun is what keeps a "Standard Monthly Plan" tier out of it — "Plan" is
    /// not one. The gap covers U+00A0 as well as spaces and tabs, because
    /// `innerText` keeps `&nbsp;` and the heading is markup that can produce
    /// one; it deliberately excludes line breaks so a heading cannot reach the
    /// next block when this runs against text that has *not* been flattened.
    private static func headingRegexes(_ phrases: [String]) -> [NSRegularExpression] {
        let noun = "(?:Usage|Used|Quota|Limit|Allowance)\\b"
        let gap = "[ \t\u{00A0}]"
        let dayGap = "[- \t\u{00A0}]"
        // A literal that failed to compile would silently disable detection,
        // so the heading tests below double as a check on these patterns.
        return phrases.compactMap { phrase in
            let pattern = phrase
                .replacingOccurrences(of: "{noun}", with: noun)
                .replacingOccurrences(of: "{gap}", with: gap)
                .replacingOccurrences(of: "{dayGap}", with: dayGap)
            return try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive])
        }
    }

    private static let monthlyHeadingRegexes = headingRegexes([
        "\\bMonth(?:ly)?{gap}*{noun}",
        "\\b(?:30|Thirty){dayGap}*Days?{gap}*{noun}"
    ])

    private static let weeklyHeadingRegexes = headingRegexes([
        "\\b(?:7|Seven){dayGap}*Days?{gap}*{noun}",
        "\\bWeek(?:ly)?{gap}*{noun}"
    ])

    /// Whether any of `regexes` matches somewhere in `text`.
    ///
    /// `firstMatch(pattern:in:)` cannot answer this: it returns nil whenever
    /// its capture group did not participate in the match, so a heading with an
    /// optional noun would read as no match at all.
    private static func anyMatch(_ regexes: [NSRegularExpression], in text: String) -> Bool {
        guard !text.isEmpty else { return false }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regexes.contains { $0.firstMatch(in: text, options: [], range: range) != nil }
    }

    /// Reads Model Studio's plan-quota meter.
    ///
    /// The meter used to render its value against its label ("0% Used"), which
    /// the two patterns above match. It now renders that value at the far end
    /// of the reset row instead —
    /// "7-Day Used … Will reset at 2026-09-16 10:03:00 (UTC+8) 100%" — and both
    /// of those patterns stop at the first digit of the timestamp, so the meter
    /// stopped parsing and neither the session import nor the background
    /// refresh could see a quota at all.
    ///
    /// The monthly meter the Standard plan moved to renders identically apart
    /// from its heading — "Monthly Usage … Will reset at 2026-09-26 00:00:00
    /// (UTC+8) 0%" — so this pattern serves both and only `meterPeriod(in:)`
    /// has to tell them apart.
    ///
    /// Anchoring on the reset row steps over the timestamp while staying
    /// specific to the row that owns the number. Barring `%` from the gap stops
    /// the match running past the meter into the progress bar's "0% / 100%"
    /// axis labels below it.
    ///
    /// Keying off the axis labels instead — take every percentage in the card,
    /// drop one "0%" and one "100%", keep the survivor — looks more robust and
    /// is not: the import sheet's embedded browser is narrow enough to scroll
    /// the axis out of the rendered text entirely, so that rule finds nothing
    /// there. Only the value itself is reliably present in both callers' text.
    private static let percentAfterResetRowPattern =
        "Will\\s*reset\\s*at[^%()]{0,60}\\(UTC[^)]{0,10}\\)\\s*(\\d+(?:\\.\\d+)?)\\s*%"

    private static func firstMatch(pattern: String, in text: String) -> String? {
        guard !text.isEmpty else { return nil }
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return nil }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: range),
              match.numberOfRanges > 1,
              let capture = Range(match.range(at: 1), in: text) else {
            return nil
        }
        return String(text[capture])
    }

    private static func planName(in text: String) -> String? {
        // MiMo renders "Lite Monthly Plan" before the renewal and validity labels.
        if let namedTier = firstMatch(
            pattern: "\\b((?:Lite|Free|Pro|Team|Enterprise|Personal|Basic|Standard|Premium)(?:\\s+[A-Za-z0-9+._-]+){0,3}\\s+Plan)\\b",
            in: text
        ) {
            return normalizedTokenPlanName(namedTier)
        }

        // Filter out generic phrases so "Token Plan" chrome never becomes
        // the plan name.
        let blacklist: Set<String> = ["token", "the", "your", "a", "an", "this", "subscription", "upgrade"]
        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let range = text.range(of: "Plan", options: .caseInsensitive, range: searchStart..<text.endIndex) {
            let lineStart = text[..<range.lowerBound].lastIndex(of: "\n") ?? text.startIndex
            let prefix = String(text[lineStart..<range.lowerBound]).trimmingCharacters(in: .whitespaces)
            let words = prefix.split(separator: " ")
            if let last = words.last {
                let candidate = last.trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
                let lowered = candidate.lowercased()
                if candidate.count >= 2, candidate.count <= 24, !blacklist.contains(lowered) {
                    return normalizedTokenPlanName(candidate + " Plan")
                }
            }
            searchStart = range.upperBound
        }
        return nil
    }

    private static func periodEnd(
        in text: String,
        resetDatePolicy: TokenPlanResetDatePolicy
    ) -> Date? {
        if let usageReset = timestamp(after: "Will\\s*reset\\s*at", in: text) {
            return usageReset
        }
        guard resetDatePolicy == .planEndFallback else { return nil }
        return timestamp(after: "(?:End\\s*Time|Valid\\s*until)", in: text)
    }

    private static func timestamp(after labelPattern: String, in text: String) -> Date? {
        let datePart = firstMatch(
            pattern: "\(labelPattern)\\s*:?\\s*(\\d{4}-\\d{2}-\\d{2})",
            in: text
        )
        guard let datePart else {
            return nil
        }
        let timePart = firstMatch(
            pattern: "\(labelPattern)\\s*:?\\s*\\d{4}-\\d{2}-\\d{2}\\s+(\\d{2}:\\d{2}(?::\\d{2})?)",
            in: text
        )
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        let utcOffsetHours = firstMatch(
            pattern: "\(labelPattern)[^\\n]{0,96}\\(\\s*UTC\\s*([+-]\\d{1,2})\\s*\\)",
            in: text
        ).flatMap(Int.init)
        formatter.timeZone = utcOffsetHours.flatMap { TimeZone(secondsFromGMT: $0 * 3_600) }
            ?? TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = timePart != nil ? "yyyy-MM-dd HH:mm:ss" : "yyyy-MM-dd"
        if timePart?.count == 5 { formatter.dateFormat = "yyyy-MM-dd HH:mm" }
        return formatter.date(from: timePart != nil ? "\(datePart) \(timePart!)" : datePart)
    }
}

