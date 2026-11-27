import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif

// MARK: - Ollama Cloud Provider Client

/// Keeps the Ollama weekly reset date stable across syncs. The settings page
/// only exposes a coarse relative countdown ("Sessions resume in 5 days"), so
/// recomputing `now + N days` on every sync would creep the displayed reset
/// forward; within one limit episode the first computed date wins.
enum OllamaWeeklyResetStore {
    private static let appGroupID = "group.com.chrisizatt.LLMUsageCounter"
    private static let resetDateKey = "ollama.weeklyReset.date"
    private static let monthlyResetDateKey = "ollama.monthlyReset.date"
    private static let sameEpisodeTolerance: TimeInterval = 1.5 * 86_400
    /// Free accounts expose "Resets in N weeks", which jumps by ~7 days when
    /// the countdown ticks. Keep the first computed date while the candidate
    /// is still inside that week-sized band.
    private static let monthlySameEpisodeTolerance: TimeInterval = 10 * 86_400

    static func stabilizedResetDate(
        candidate: Date,
        now: Date = Date(),
        defaults overrideDefaults: UserDefaults? = nil
    ) -> Date {
        stabilize(
            candidate: candidate,
            now: now,
            defaults: overrideDefaults,
            key: resetDateKey,
            tolerance: sameEpisodeTolerance
        )
    }

    static func stabilizedMonthlyResetDate(
        candidate: Date,
        now: Date = Date(),
        defaults overrideDefaults: UserDefaults? = nil
    ) -> Date {
        stabilize(
            candidate: candidate,
            now: now,
            defaults: overrideDefaults,
            key: monthlyResetDateKey,
            tolerance: monthlySameEpisodeTolerance
        )
    }

    private static func stabilize(
        candidate: Date,
        now: Date,
        defaults overrideDefaults: UserDefaults?,
        key: String,
        tolerance: TimeInterval
    ) -> Date {
        let defaults = overrideDefaults ?? UserDefaults(suiteName: appGroupID) ?? .standard
        if let stored = defaults.object(forKey: key) as? Date,
           stored > now,
           abs(stored.timeIntervalSince(candidate)) <= tolerance {
            return stored
        }
        defaults.set(candidate, forKey: key)
        return candidate
    }
}

public struct OllamaProviderClient: ProviderClient {
    public let providerID: ProviderID = .ollama

    public init() {}

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        guard let credentials, !credentials.isEmpty else {
            throw ProviderFetchError.notConfigured
        }

        let rawCookie = credentials.normalizedAccessToken
            ?? credentials.extraFields?["ollamaCookie"]
            ?? credentials.accountIdentifier

        guard let rawCookie = rawCookie?.trimmingCharacters(in: .whitespacesAndNewlines),
              !rawCookie.isEmpty else {
            throw ProviderFetchError.notConfigured
        }

        let sessionCookie = normalizeCookie(rawCookie)
        let customURLString = credentials.customEndpoint?.trimmingCharacters(in: .whitespacesAndNewlines)
        let endpointURL = (customURLString?.isEmpty == false ? URL(string: customURLString!) : nil)
            ?? URL(string: "https://ollama.com/settings")!

        var request = URLRequest(url: endpointURL, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.setValue(sessionCookie, forHTTPHeaderField: "Cookie")
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Safari/537.36",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw ProviderFetchError.networkError(underlying: error)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw ProviderFetchError.networkError(underlying: NSError(domain: "OllamaProvider", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid response from ollama.com"]))
        }

        if httpResponse.statusCode == 401 || httpResponse.statusCode == 403 || httpResponse.url?.path.contains("/login") == true {
            throw ProviderFetchError.credentialExpired("Ollama session cookie expired or invalid. Please update in settings.")
        }

        guard (200...299).contains(httpResponse.statusCode) else {
            throw ProviderFetchError.parsingError("HTTP \(httpResponse.statusCode) from ollama.com")
        }

        guard let html = String(data: data, encoding: .utf8) else {
            throw ProviderFetchError.parsingError("Unable to decode Ollama response HTML")
        }

        return try parseOllamaSettingsHTML(html, fetchedAt: Date())
    }

    private func normalizeCookie(_ input: String) -> String {
        var trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix("Cookie:") {
            trimmed = trimmed.replacingOccurrences(of: "Cookie:", with: "").trimmingCharacters(in: .whitespaces)
        }
        if trimmed.contains("__Secure-session=") {
            return trimmed
        }
        return "__Secure-session=\(trimmed)"
    }

    private struct ExtractedMetric {
        let percent: Double
        let resetDate: Date?
        let resetDescription: String?
    }

    /// A dollar-denominated monthly meter ("$0 of $60 used") shown on newer
    /// paid Ollama settings pages in place of the legacy percent meters.
    private struct ExtractedDollarMetric {
        let used: Double
        let total: Double
        let resetDate: Date?
        let resetDescription: String?
    }

    private struct WeeklyLimitBanner {
        let resumeDate: Date?
    }

    func parseOllamaSettingsHTML(
        _ html: String,
        fetchedAt: Date,
        defaults: UserDefaults? = nil
    ) throws -> QuotaSnapshot {
        if html.contains("Sign in to Ollama") || (html.contains("/login") && !looksLikeSignedInOllamaSettings(html)) {
            throw ProviderFetchError.credentialExpired("Ollama session cookie expired or invalid. Please update in settings.")
        }

        var windows: [QuotaWindow] = []

        let (sessionChunk, weeklyChunk, includedChunk, monthlyChunk) = extractSections(from: html)
        let renderedText = normalizedRenderedText(from: html)
        let (renderedSessionChunk, renderedWeeklyChunk, renderedIncludedChunk, renderedMonthlyChunk) = extractSections(from: renderedText)
        // The weekly-limit banner sits between the two usage headings, so it is
        // detected once against the whole usage region and attributed to the
        // weekly window rather than whichever chunk it happens to land in.
        let banner = parseWeeklyLimitBanner(
            in: (sessionChunk ?? "") + (weeklyChunk ?? ""),
            now: fetchedAt
        ) ?? parseWeeklyLimitBanner(
            in: (renderedSessionChunk ?? "") + (renderedWeeklyChunk ?? ""),
            now: fetchedAt
        )

        // Newer paid pages ("Included usage Pro") replace the legacy percent
        // meters with a single monthly dollar budget: "Monthly usage
        // $0 of $60 used". Parse it first so it wins over any stale
        // Session/Weekly percent meters, which remain the fallback for
        // pages that still expose them.
        let monthlyDollarMetric = (monthlyChunk.flatMap { parseMonthlyDollarMetric(from: $0, now: fetchedAt) })
            ?? (renderedMonthlyChunk.flatMap { parseMonthlyDollarMetric(from: $0, now: fetchedAt) })
            ?? (includedChunk.flatMap { parseMonthlyDollarMetric(from: $0, now: fetchedAt) })
            ?? (renderedIncludedChunk.flatMap { parseMonthlyDollarMetric(from: $0, now: fetchedAt) })
        if let monthlyDollarMetric {
            var resetDate = monthlyDollarMetric.resetDate
            if let candidate = resetDate {
                resetDate = OllamaWeeklyResetStore.stabilizedMonthlyResetDate(
                    candidate: candidate,
                    now: fetchedAt,
                    defaults: defaults
                )
            }
            windows.append(
                QuotaWindow(
                    label: "Monthly usage",
                    windowKind: .monthly,
                    used: monthlyDollarMetric.used,
                    total: monthlyDollarMetric.total,
                    resetDate: resetDate,
                    unit: "USD",
                    subtitle: monthlyDollarMetric.resetDescription ?? "Monthly included usage"
                )
            )
        }

        if let sessionChunk {
            let cleanedChunk = banner == nil ? sessionChunk : removingWeeklyBannerPhrases(from: sessionChunk)
            let sessionMetric = parseMetricFromChunk(cleanedChunk, isWeekly: false, now: fetchedAt)
            let renderedSessionMetric = renderedSessionChunk.flatMap {
                parseMetricFromChunk($0, isWeekly: false, now: fetchedAt)
            }
            if let sessionMetric = sessionMetric ?? renderedSessionMetric {
                var resetDate = sessionMetric.resetDate ?? renderedSessionMetric?.resetDate
                var resetDescription = sessionMetric.resetDescription ?? renderedSessionMetric?.resetDescription
                if banner != nil, let candidate = resetDate, candidate.timeIntervalSince(fetchedAt) >= 86_400 {
                    resetDate = nil
                    resetDescription = nil
                }
                windows.append(
                    QuotaWindow(
                        label: "Session usage",
                        windowKind: .session,
                        used: sessionMetric.percent,
                        total: 100,
                        resetDate: resetDate,
                        unit: "%",
                        subtitle: resetDescription ?? (banner == nil ? "5-hour sliding window" : "Blocked until weekly reset")
                    )
                )
            }
        }

        if let weeklyChunk {
            let weeklyMetric = parseMetricFromChunk(weeklyChunk, isWeekly: true, now: fetchedAt)
            let renderedWeeklyMetric = renderedWeeklyChunk.flatMap {
                parseMetricFromChunk($0, isWeekly: true, now: fetchedAt)
            }
            if let percent = weeklyMetric?.percent ?? renderedWeeklyMetric?.percent ?? (banner == nil ? nil : 100) {
                var resetDate = weeklyMetric?.resetDate ?? renderedWeeklyMetric?.resetDate
                var subtitle = weeklyMetric?.resetDescription
                    ?? renderedWeeklyMetric?.resetDescription
                    ?? "Weekly rolling window"
                if let banner {
                    resetDate = banner.resumeDate ?? resetDate
                    subtitle = "Weekly limit reached"
                }
                if let candidate = resetDate {
                    resetDate = OllamaWeeklyResetStore.stabilizedResetDate(candidate: candidate, now: fetchedAt, defaults: defaults)
                }
                windows.append(
                    QuotaWindow(
                        label: "Weekly usage",
                        windowKind: .weekly,
                        used: percent,
                        total: 100,
                        resetDate: resetDate,
                        unit: "%",
                        subtitle: subtitle
                    )
                )
            }
        }

        let hasMonthlyDollarMeter = windows.contains { $0.windowKind == .monthly }
        let parsedPaidMeter = windows.contains { $0.windowKind == .session || $0.windowKind == .weekly }
        if !parsedPaidMeter, !hasMonthlyDollarMeter, let includedChunk {
            let includedMetric = parseMetricFromChunk(includedChunk, isWeekly: false, now: fetchedAt)
            let renderedIncludedMetric = renderedIncludedChunk.flatMap {
                parseMetricFromChunk($0, isWeekly: false, now: fetchedAt)
            }
            if let includedMetric = includedMetric ?? renderedIncludedMetric {
                var resetDate = includedMetric.resetDate ?? renderedIncludedMetric?.resetDate
                let subtitle = includedMetric.resetDescription
                    ?? renderedIncludedMetric?.resetDescription
                    ?? "Monthly included usage"
                if let candidate = resetDate {
                    resetDate = OllamaWeeklyResetStore.stabilizedMonthlyResetDate(
                        candidate: candidate,
                        now: fetchedAt,
                        defaults: defaults
                    )
                }
                windows.append(
                    QuotaWindow(
                        label: "Free usage",
                        windowKind: .monthly,
                        used: includedMetric.percent,
                        total: 100,
                        resetDate: resetDate,
                        unit: "%",
                        subtitle: subtitle
                    )
                )
            }
        }

        guard !windows.isEmpty else {
            if html.contains("Sign in") || html.contains("Log in") {
                throw ProviderFetchError.credentialExpired("Ollama session cookie expired. Please update in settings.")
            }
            throw ProviderFetchError.parsingError("Could not find Session, Weekly, Free, or Monthly usage on ollama.com/settings")
        }

        return QuotaSnapshot(
            providerID: .ollama,
            displayName: "Ollama",
            planName: extractOllamaPlanName(from: html, renderedText: renderedText),
            windows: windows,
            stats: [],
            balances: [],
            signals: [],
            events: [],
            fetchState: .success,
            fetchedAt: fetchedAt
        )
    }

    private func extractSections(from html: String) -> (session: String?, weekly: String?, included: String?, monthly: String?) {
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

    private func looksLikeSignedInOllamaSettings(_ html: String) -> Bool {
        html.localizedCaseInsensitiveContains("Session usage")
            || html.localizedCaseInsensitiveContains("Weekly usage")
            || html.localizedCaseInsensitiveContains("Included usage")
            || html.localizedCaseInsensitiveContains("Monthly usage")
            || rangeOfUsageHeading("Free usage", in: html) != nil
    }

    private func extractOllamaPlanName(from html: String, renderedText: String) -> String? {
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
    private func rangeOfUsageHeading(_ heading: String, in html: String) -> Range<String.Index>? {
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

    private func isStandaloneUsageHeading(after: String.Index, in html: String) -> Bool {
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

    private func normalizedRenderedText(from html: String) -> String {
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

    private func parseWeeklyLimitBanner(in usageRegion: String, now: Date) -> WeeklyLimitBanner? {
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

    private func removingWeeklyBannerPhrases(from chunk: String) -> String {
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
    private func parseMonthlyDollarMetric(from chunk: String, now: Date) -> ExtractedDollarMetric? {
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
    private func parseResetCountdown(in chunk: String, now: Date) -> (date: Date?, description: String?) {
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

    private func parseMetricFromChunk(_ chunk: String, isWeekly: Bool, now: Date) -> ExtractedMetric? {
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

    private func firstMatch(in text: String, pattern: String) -> String? {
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

    private func firstMatchGroups(in text: String, pattern: String) -> [String]? {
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

