import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif

// MARK: - Muse Code subscription web metering (dev.meta.ai/usage)

/// A subscription-quota reading scraped from the Meta Model API usage page.
/// Muse Code subscriptions surface "Current usage" and "Weekly limit" percent
/// meters (plus the weekly reset time) that the CLI does not expose yet.
// MARK: - MuseSubscriptionWebReading
public nonisolated struct MuseSubscriptionWebReading: Sendable, Equatable, Codable {
    public let planName: String?
    public let currentUsedPercent: Double?
    /// The rolling current-window reset. The console renders it as a bare
    /// clock time ("Resets at 9:18 PM") because the window is hours long.
    public let currentResetAt: Date?
    public let weeklyUsedPercent: Double?
    public let weeklyResetAt: Date?

    public init(
        planName: String?,
        currentUsedPercent: Double?,
        currentResetAt: Date? = nil,
        weeklyUsedPercent: Double?,
        weeklyResetAt: Date?
    ) {
        self.planName = planName
        self.currentUsedPercent = currentUsedPercent
        self.currentResetAt = currentResetAt
        self.weeklyUsedPercent = weeklyUsedPercent
        self.weeklyResetAt = weeklyResetAt
    }

    /// A reading with no meter is not a successful scrape: the plan name also
    /// appears on upsell chrome for accounts without a subscription.
    public var isEmpty: Bool {
        currentUsedPercent == nil && weeklyUsedPercent == nil
    }
}

/// Scrapes the Meta usage console for the Muse Code subscription meters using
/// the same imported dev.meta.ai session as the billing reader. A plain
/// request is tried first (it can see server-rendered markup and RSC
/// payloads); on macOS a hidden rendered load is the fallback for
/// client-side-only rollouts of the console.
public struct MuseSubscriptionWebClient: Sendable {
    public let baseURL: URL
    public let cookieDomains: [String]

    public init(baseURL: URL, cookieDomains: [String]) {
        self.baseURL = baseURL
        self.cookieDomains = cookieDomains
    }

    public func fetch(
        cookieHeader: String,
        now: Date,
        persistCookieHeader: ((String) async -> Bool)? = nil
    ) async -> MuseSubscriptionWebReading? {
        guard !cookieHeader.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
        }

        if let reading = await fetchViaURLSession(
            cookieHeader: cookieHeader,
            now: now,
            persistCookieHeader: persistCookieHeader
        ) {
            return reading
        }

        #if os(macOS)
        return await MuseSubscriptionRenderedPageReader.read(
            url: baseURL,
            cookieHeader: cookieHeader,
            now: now
        )
        #else
        return nil
        #endif
    }

    private func fetchViaURLSession(
        cookieHeader: String,
        now: Date,
        persistCookieHeader: ((String) async -> Bool)?
    ) async -> MuseSubscriptionWebReading? {
        var request = URLRequest(url: baseURL, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Safari/537.36",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")

        // Cookie-inert session: the console rotates session cookies via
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

        if let rotatedHeader = ImportedCookieHeaderMerger.mergedHeader(
            existingHeader: cookieHeader,
            response: httpResponse,
            requestURL: baseURL,
            allowedDomains: cookieDomains
        ), rotatedHeader != cookieHeader {
            guard let persistCookieHeader,
                  await persistCookieHeader(rotatedHeader) else {
                print("[MuseSubscriptionWebClient] Rotated cookies were received but could not be persisted")
                return nil
            }
        }

        return Self.parse(html: html, now: now)
    }

    // MARK: Parsing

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

    private static func parseText(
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
    private static func labeledBlock(label: String, stops: [String], in text: String) -> String? {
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

    private static func labeledUsedPercent(label: String, stops: [String], in text: String) -> Double? {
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

    private static func usedPercent(in block: String, requireUsedSuffix: Bool = false) -> Double? {
        let candidate = firstMatch(pattern: "(\\d+(?:\\.\\d+)?)\\s*%\\s*used", in: block)
            ?? (requireUsedSuffix ? nil : firstMatch(pattern: "(\\d+(?:\\.\\d+)?)\\s*%", in: block))
        guard let value = candidate.flatMap(Double.init), (0...100).contains(value) else { return nil }
        return value
    }

    private static func subscriptionPlanName(in text: String) -> String? {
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

    private static func assembledResetDate(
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

    private static func adjustedHour(_ hour: Int?, meridiem: String?) -> Int? {
        guard let hour else { return nil }
        guard let meridiem = meridiem?.lowercased() else { return hour }
        if meridiem == "p" { return hour == 12 ? 12 : hour + 12 }
        return hour == 12 ? 0 : hour
    }

    private static func monthNumber(_ name: String?) -> Int? {
        guard let prefix = name?.lowercased().prefix(3), prefix.count == 3 else { return nil }
        let months = ["jan", "feb", "mar", "apr", "may", "jun", "jul", "aug", "sep", "oct", "nov", "dec"]
        guard let index = months.firstIndex(of: String(prefix)) else { return nil }
        return index + 1
    }

    private static func firstMatch(pattern: String, in text: String) -> String? {
        matchGroups(pattern: pattern, in: text)?[1]
    }

    /// 1-indexed capture groups of the first match; nil entries for
    /// unmatched optional groups. Index 0 is unused.
    private static func matchGroups(pattern: String, in text: String) -> [String?]? {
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

#if os(macOS)
/// Uses the persistent console session, including refreshed cookies and local storage.
@MainActor
private enum MuseSubscriptionRenderedPageReader {
    static func read(url: URL, cookieHeader: String, now: Date) async -> MuseSubscriptionWebReading? {
        guard let text = try? await ImportedSessionPageReader.read(url: url, cookieHeader: cookieHeader, isReady: {
            let reading = MuseSubscriptionWebClient.parse(renderedText: $0, now: now)
            return reading?.currentUsedPercent != nil && reading?.weeklyUsedPercent != nil
        }) else { return nil }
        return MuseSubscriptionWebClient.parse(renderedText: text, now: now)
    }
}
#endif

/// Same anti-abuse posture as the billing cache: the usage console is an
/// authenticated browser surface, so live fetches are capped at
/// `MetaWebBillingRefreshCadence` (hourly on success, 6-hourly after a
/// failure) and the last reading is persisted across launches.
actor MuseSubscriptionRefreshCache {
    enum FetchDecision {
        case fetch
        case cached(MuseSubscriptionWebReading?)
    }

    private struct PersistedState: Codable {
        let sessionFingerprint: String
        var reading: MuseSubscriptionWebReading?
        var lastSuccessfulFetchAt: Date?
        var lastAttemptAt: Date?
    }

    static let shared = MuseSubscriptionRefreshCache()

    private static let appGroupID = "group.com.chrisizatt.LLMUsageCounter"
    private static let defaultPersistenceKey = "meta.museSubscriptionRefreshCache.v1"

    private let defaults: UserDefaults
    private let persistenceKey: String
    private var state: PersistedState?

    init(
        defaults: UserDefaults? = nil,
        persistenceKey: String = MuseSubscriptionRefreshCache.defaultPersistenceKey
    ) {
        self.defaults = defaults
            ?? UserDefaults(suiteName: Self.appGroupID)
            ?? .standard
        self.persistenceKey = persistenceKey
        state = self.defaults.data(forKey: persistenceKey).flatMap {
            try? JSONDecoder().decode(PersistedState.self, from: $0)
        }
    }

    func decision(for cookieHeader: String, now: Date) -> FetchDecision {
        let fingerprint = Self.fingerprint(for: cookieHeader)
        guard let state, state.sessionFingerprint == fingerprint else {
            return .fetch
        }
        guard !MetaWebBillingRefreshCadence.isDue(
            now: now,
            lastSuccessfulFetchAt: state.lastSuccessfulFetchAt,
            lastAttemptAt: state.lastAttemptAt
        ) else {
            return .fetch
        }
        return .cached(state.reading)
    }

    @discardableResult
    func recordResult(
        _ reading: MuseSubscriptionWebReading?,
        for cookieHeader: String,
        now: Date
    ) -> MuseSubscriptionWebReading? {
        let fingerprint = Self.fingerprint(for: cookieHeader)
        var next = state?.sessionFingerprint == fingerprint
            ? state!
            : PersistedState(
                sessionFingerprint: fingerprint,
                reading: nil,
                lastSuccessfulFetchAt: nil,
                lastAttemptAt: nil
            )

        next.lastAttemptAt = now
        if let reading {
            next.reading = reading
            next.lastSuccessfulFetchAt = now
        }
        state = next
        persist()

        return reading ?? next.reading
    }

    private func persist() {
        guard let state, let data = try? JSONEncoder().encode(state) else { return }
        defaults.set(data, forKey: persistenceKey)
    }

    /// Cache partitioning only: this prevents cross-session readings without
    /// persisting the imported cookie header outside Keychain.
    private static func fingerprint(for value: String) -> String {
        var hash: UInt64 = 0xcbf29ce484222325
        for byte in value.utf8 {
            hash ^= UInt64(byte)
            hash &*= 0x100000001b3
        }
        return String(hash, radix: 16)
    }
}
