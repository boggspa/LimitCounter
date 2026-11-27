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

public struct MetaProviderClient: UserInitiatedProviderClient {

    public let providerID: ProviderID = .meta

    /// Injectable so tests never spawn the real CLI (which would make them
    /// depend on the machine's live Muse subscription).
    private let museCliProbe: @Sendable ([String: String], Date, Bool) async -> MuseCliSubscriptionReading?

    public init() {
        museCliProbe = { fields, now, userInitiated in
            await MetaProviderClient.probeMuseCli(
                fields: fields,
                now: now,
                userInitiated: userInitiated
            )
        }
    }

    init(
        museCliProbe: @escaping @Sendable ([String: String], Date, Bool) async -> MuseCliSubscriptionReading?
    ) {
        self.museCliProbe = museCliProbe
    }

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        try await fetchSnapshot(credentials: credentials, userInitiated: false)
    }

    public func fetchSnapshot(
        credentials: ProviderCredential?,
        userInitiated: Bool
    ) async throws -> QuotaSnapshot {
        let now = Date()
        let fields = credentials?.extraFields ?? [:]
        let access = resolveMuseAccess(credentials: credentials)
        defer { access?.stop() }

        let local = access.flatMap { MuseLocalUsageReader.read(rootURL: $0.url, now: now) }
        let taskWraith = TaskWraithSpendReader.read(provider: .meta, now: now)

        // Meta's authenticated billing page applies browser-level abuse controls,
        // so never poll it at the dashboard's cadence. A cached reading remains
        // useful while local Muse telemetry continues to update in real time.
        let webCookie = fields[SpendProviderCredentialField.metaCookieHeader]
        let hasSubscriptionImport = fields[SpendProviderCredentialField.museCachedAt] != nil
            || fields[SpendProviderCredentialField.museCachedWeeklyPercent] != nil
        let webReading: WebBillingReading?
        if let webCookie, !webCookie.isEmpty, !hasSubscriptionImport {
            let cache = MetaWebBillingRefreshCache.shared
            switch await cache.decision(for: webCookie, now: now) {
            case .cached(let reading):
                webReading = reading
            case .fetch:
                let liveReading = await WebBillingClient(
                    // Honour the user's own configured URL like every other
                    // browser-meter site does. This one went straight at a
                    // fallback that embedded the maintainer's project and team
                    // ids, so a Meta user who had not set an override was
                    // navigated — carrying their own session cookies — to the
                    // maintainer's project billing page rather than their own.
                    // The fallback is now the bare console page and lets Meta
                    // resolve the signed-in account; if that page turns out not
                    // to select a project on its own, the read fails visibly and
                    // the user sets an override, which beats silently reading
                    // somebody else's.
                    baseURL: BrowserSessionRefreshPolicy.validatedURL(
                        fields[SpendProviderCredentialField.browserSessionURL],
                        fallback: URL(string: "https://dev.meta.ai/billing/")!
                    ),
                    cookieDomains: ["meta.ai", "meta.com"]
                ).fetch(
                    cookieHeader: webCookie,
                    now: now,
                    persistCookieHeader: {
                        await persistImportedCookieHeader(
                            $0,
                            providerID: .meta,
                            field: SpendProviderCredentialField.metaCookieHeader
                        )
                    }
                )
                webReading = await cache.recordResult(
                    liveReading,
                    for: webCookie,
                    now: now
                )
            }
        } else {
            webReading = nil
        }

        // One rendered subscription request fits within the provider timeout.
        // Avoid an extra billing navigation or CLI probe when this source exists.
        let museBrowserResult: BrowserMeterResult<MuseSubscriptionWebReading>?
        if let webCookie, !webCookie.isEmpty, hasSubscriptionImport {
            let endpoint = BrowserSessionRefreshPolicy.validatedURL(
                fields[SpendProviderCredentialField.browserSessionURL],
                // Bare console page, as above: no maintainer project or team id.
                fallback: URL(string: "https://dev.meta.ai/usage/")!
            )
            museBrowserResult = await BrowserMeterRefreshStore.shared.read(
                url: endpoint,
                sessionID: fields[SpendProviderCredentialField.browserSessionID] ?? webCookie,
                initial: Self.cachedMuseSubscriptionReading(from: fields),
                initialAt: ProviderDateParser.parse(fields[SpendProviderCredentialField.museCachedAt]),
                interval: 60 * 60,
                failureInterval: 6 * 60 * 60,
                now: now
            ) {
                #if os(macOS)
                let text = try await ImportedSessionPageReader.read(url: endpoint, cookieHeader: webCookie) {
                    let reading = MuseSubscriptionWebClient.parse(renderedText: $0, now: now)
                    return reading?.currentUsedPercent != nil && reading?.weeklyUsedPercent != nil
                }
                guard let reading = MuseSubscriptionWebClient.parse(renderedText: text, now: now) else {
                    throw ProviderFetchError.parsingError("Muse subscription meters unavailable.")
                }
                return reading
                #else
                throw ProviderFetchError.credentialExpired("Reconnect Muse in the browser on your Mac.")
                #endif
            }
        } else {
            museBrowserResult = nil
        }
        if let failure = museBrowserResult?.failureError { throw failure }
        let museCliReading = museBrowserResult != nil ? nil : await museCliProbe(fields, now, userInitiated)
        let museSubscription = Self.museSubscriptionMeters(
            cli: museCliReading,
            live: museBrowserResult?.value,
            cached: Self.cachedMuseSubscriptionReading(from: fields),
            now: now
        )

        let preload = positiveDouble(fields[SpendProviderCredentialField.manualTopUpTotal])
             ?? positiveDouble(fields[SpendProviderCredentialField.manualAllowance])
        // Web reading overrides manual remaining when present.
        let remaining = webReading?.balance
             ?? nonnegativeDouble(fields[SpendProviderCredentialField.manualCurrentBalance])
        // Web reading overrides manual spend when present.
        let manualSpent = webReading?.spend
             ?? nonnegativeDouble(fields[SpendProviderCredentialField.manualSpent])
        let currency = webReading?.currency
             ?? normalizedCurrency(fields[SpendProviderCredentialField.manualCurrency])
        let manualResetAt = webReading?.periodEnd
             ?? ProviderDateParser.parse(fields[SpendProviderCredentialField.manualResetAt])
        let resetAt = manualResetAt ?? MetaBillingReset.nextResetDate(from: now)
        let softBudget = ProviderMonthlyBudgetStore.nonisolatedBudgetUSD(for: .meta) ?? 15.0
        let planName = museSubscription.planName
             ?? fields[SpendProviderCredentialField.manualPlanName]?.trimmingCharacters(
                in: .whitespacesAndNewlines
             ).nilIfEmpty
             ?? "API Credits"

        let observedMonth = observedMonthCostUSD(local: local, taskWraith: taskWraith)
        let remainingAdjustment: MetaRemainingWatermarkStore.Adjustment? = remaining.map { anchored in
            // Include currency + doctrine so GBP/EUR FX enablement rebases stale USD-only state.
            let signature = [
                "fx-v1",
                currency,
                fields[SpendProviderCredentialField.manualTopUpTotal]
                    ?? fields[SpendProviderCredentialField.manualAllowance]
                    ?? "",
                fields[SpendProviderCredentialField.manualCurrentBalance] ?? ""
            ].joined(separator: "|")
            return MetaRemainingWatermarkStore.adjustment(
                anchoredRemaining: anchored,
                currentObservedMonthUSD: observedMonth,
                currency: currency,
                signature: signature,
                now: now
            )
        }
        let displayRemaining = remainingAdjustment?.effectiveRemaining
        let remainingLocalDecrement = remainingAdjustment?.localDecrementUSD ?? 0
        let remainingDrivenSubtitle = remainingLocalDecrement > 0
             ? "Manual remaining minus tracked Muse spend since anchor"
             : nil

        // Subscription meters lead the card: they are the live quota story,
        // while the credit/spend windows below are billing anchors.
        var windows: [QuotaWindow] = museSubscription.windows.map { window in
            guard let museBrowserResult else { return window }
            return QuotaWindow(
                label: window.label, windowKind: window.windowKind,
                used: window.used, total: window.total, resetDate: window.resetDate,
                unit: window.unit, subtitle: museBrowserResult.sourceDescription
            )
        }
        var balances: [QuotaBalance] = []
        var signals: [QuotaSignal] = []

        if let preload, let displayRemaining,
           let creditUsed = DeepSeekTopUpMeter.creditUsed(
            totalTopUp: preload,
            currentBalance: displayRemaining
           ) {
            windows.append(
                QuotaWindow(
                    label: "Credit used",
                    windowKind: .monthly,
                    used: creditUsed,
                    total: preload,
                    resetDate: resetAt,
                    unit: currency,
                    subtitle: remainingLocalDecrement > 0
                        ? "Preload minus remaining, auto-advanced by Muse spend"
                        : "Configured preload minus remaining Meta balance"
                )
            )
        }

        if local == nil, let estimated = taskWraith?.currentMonthCostUSD, estimated > 0 {
            windows.append(
                QuotaWindow(
                    label: "TaskWraith estimate",
                    windowKind: .monthly,
                    used: estimated,
                    total: softBudget,
                    resetDate: resetAt,
                    unit: "USD",
                    subtitle: "Muse session tokens × catalog rates"
                )
            )
        }

        if let preload {
            balances.append(
                QuotaBalance(label: "Preload credit", amount: preload, unit: currency, subtitle: "Manual billing anchor")
            )
        }
        if let displayRemaining {
            balances.append(
                QuotaBalance(
                    label: "Remaining balance",
                    amount: displayRemaining,
                    unit: currency,
                    subtitle: remainingDrivenSubtitle ?? "Manual billing anchor"
                )
            )
        }
        var stats: [QuotaStat] = []
        if let local {
            stats.append(
                QuotaStat(
                    label: "Local 30D cost",
                    value: local.last30DaysCostUSD,
                    unit: "USD",
                    subtitle: "Muse session projection"
                )
            )
            if local.inputTokens > 0 {
                stats.append(
                    QuotaStat(label: "Input tokens", value: local.inputTokens, unit: "tokens", subtitle: "Muse sessions")
                )
            }
            if local.outputTokens > 0 {
                stats.append(
                    QuotaStat(label: "Output tokens", value: local.outputTokens, unit: "tokens", subtitle: "Muse sessions")
                )
            }
        }
        if let taskWraith {
            stats.append(
                QuotaStat(
                    label: "TaskWraith 35D estimate",
                    value: taskWraith.last35DaysCostUSD,
                    unit: "USD",
                    subtitle: "Not vendor billing"
                )
            )
        }

        let hasAnchors = preload != nil || remaining != nil || manualSpent != nil
        guard !windows.isEmpty || local != nil || hasAnchors || taskWraith != nil else {
            throw ProviderFetchError.notConfigured
        }

        return QuotaSnapshot(
            providerID: .meta,
            displayName: ProviderID.meta.snapshotDisplayName,
            planName: planName,
            windows: windows,
            stats: stats,
            balances: balances,
            signals: signals,
            events: local?.events ?? taskWraith?.events ?? [],
            analyticsBuckets: local?.analyticsBuckets.isEmpty == false
                ? (local?.analyticsBuckets ?? [])
                : (taskWraith?.analyticsBuckets ?? []),
            fetchState: .success,
            fetchedAt: museBrowserResult?.fetchedAt ?? now
        )
    }

    struct MuseSubscriptionMeterAssembly {
        let windows: [QuotaWindow]
        let planName: String?
    }

    /// Builds the subscription meters from the best source available per
    /// field: the local CLI first, then the live (or cadence-cached) web
    /// reading, then the values captured by the import sheet — so a partial
    /// parse from any one source cannot blank a meter.
    static func museSubscriptionMeters(
        cli: MuseCliSubscriptionReading?,
        live: MuseSubscriptionWebReading?,
        cached: MuseSubscriptionWebReading?,
        now: Date
    ) -> MuseSubscriptionMeterAssembly {
        let currentPercent = cli?.currentUsedPercent
            ?? live?.currentUsedPercent
            ?? cached?.currentUsedPercent
        let weeklyPercent = cli?.weeklyUsedPercent
            ?? live?.weeklyUsedPercent
            ?? cached?.weeklyUsedPercent
        let planName = cli?.planName ?? live?.planName ?? cached?.planName

        let currentFromCli = cli?.currentUsedPercent != nil
        let weeklyFromCli = cli?.weeklyUsedPercent != nil

        // Each reset belongs to whichever source supplied that meter.
        let webCurrentReset = live?.currentUsedPercent != nil ? live?.currentResetAt : nil
        let currentReset = acceptedCurrentReset(
            currentFromCli
                ? cli?.currentResetAt
                : (webCurrentReset ?? cached?.currentResetAt ?? live?.currentResetAt),
            now: now
        )
        let webWeeklyReset = live?.weeklyUsedPercent != nil ? live?.weeklyResetAt : nil
        let weeklyReset = acceptedWeeklyReset(
            weeklyFromCli
                ? cli?.weeklyResetAt
                : (webWeeklyReset ?? cached?.weeklyResetAt ?? live?.weeklyResetAt),
            now: now
        )

        func subtitle(fromCli: Bool, live liveValue: Double?) -> String {
            if fromCli { return "Muse Code subscription — local CLI" }
            if liveValue != nil { return "Muse Code subscription — dev.meta.ai/usage" }
            return "Muse Code subscription — captured at import"
        }

        var windows: [QuotaWindow] = []
        if let currentPercent {
            windows.append(
                QuotaWindow(
                    label: "Current usage",
                    windowKind: .session,
                    used: currentPercent,
                    total: 100,
                    resetDate: currentReset,
                    unit: "%",
                    subtitle: subtitle(fromCli: currentFromCli, live: live?.currentUsedPercent)
                )
            )
        }
        if let weeklyPercent {
            windows.append(
                QuotaWindow(
                    label: "Weekly limit",
                    windowKind: .weekly,
                    used: weeklyPercent,
                    total: 100,
                    resetDate: weeklyReset,
                    unit: "%",
                    subtitle: subtitle(fromCli: weeklyFromCli, live: live?.weeklyUsedPercent)
                )
            )
        }
        return MuseSubscriptionMeterAssembly(windows: windows, planName: planName)
    }

    /// The current window rolls in hours; a reset beyond a day is a misparse,
    /// and an expired one would zero the meter's fraction.
    private static func acceptedCurrentReset(_ candidate: Date?, now: Date) -> Date? {
        guard let candidate,
              candidate > now,
              candidate <= now.addingTimeInterval(25 * 60 * 60) else {
            return nil
        }
        return candidate
    }

    /// Runs the local CLI probe behind its own cadence cache. A manual refresh
    /// re-probes immediately; otherwise the last reading is reused.
    static func probeMuseCli(
        fields: [String: String],
        now: Date,
        userInitiated: Bool
    ) async -> MuseCliSubscriptionReading? {
        #if os(macOS)
        let cache = MuseCliRefreshCache.shared
        switch await cache.decision(now: now, userInitiated: userInitiated) {
        case .cached(let reading):
            return reading
        case .fetch:
            guard let resolved = MuseCliBinaryLocator.resolve(fields: fields) else {
                print("[MuseCliUsage] No runnable `muse` launcher: grant the Muse CLI folder in Settings")
                // Records the attempt so a missing CLI backs off rather than
                // re-resolving on every refresh.
                return await cache.recordResult(nil, now: now)
            }
            print("[MuseCliUsage] Probing subscription meters via \(resolved.url.path)")
            // The probe blocks on a pty read loop; keep it off the cooperative
            // executor so it cannot stall other provider refreshes.
            let reading = await withCheckedContinuation { continuation in
                DispatchQueue.global(qos: .utility).async {
                    let value = MuseCliUsageProbe.probe(binaryURL: resolved.url, now: now)
                    resolved.stop()
                    continuation.resume(returning: value)
                }
            }
            if let reading {
                print("[MuseCliUsage] Read current=\(reading.currentUsedPercent.map { "\($0)%" } ?? "—") weekly=\(reading.weeklyUsedPercent.map { "\($0)%" } ?? "—")")
            }
            return await cache.recordResult(reading, now: now)
        }
        #else
        return nil
        #endif
    }

    /// Weekly resets more than 8 days out are misparses; expired resets would
    /// zero the meter's fraction, so both render as a meter without a date.
    private static func acceptedWeeklyReset(_ candidate: Date?, now: Date) -> Date? {
        guard let candidate,
              candidate > now,
              candidate <= now.addingTimeInterval(8 * 24 * 60 * 60) else {
            return nil
        }
        return candidate
    }

    static func cachedMuseSubscriptionReading(from fields: [String: String]) -> MuseSubscriptionWebReading? {
        let reading = MuseSubscriptionWebReading(
            planName: fields[SpendProviderCredentialField.museCachedPlanName]?
                .trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            currentUsedPercent: nonnegativePercent(fields[SpendProviderCredentialField.museCachedCurrentPercent]),
            currentResetAt: ProviderDateParser.parse(fields[SpendProviderCredentialField.museCachedCurrentResetAt]),
            weeklyUsedPercent: nonnegativePercent(fields[SpendProviderCredentialField.museCachedWeeklyPercent]),
            weeklyResetAt: ProviderDateParser.parse(fields[SpendProviderCredentialField.museCachedWeeklyResetAt])
        )
        return reading.isEmpty ? nil : reading
    }

    private func observedMonthCostUSD(
        local: MuseLocalUsageSummary?,
        taskWraith: TaskWraithSpendSummary?
    ) -> Double? {
        switch (local?.currentMonthCostUSD, taskWraith?.currentMonthCostUSD) {
        case let (local?, tw?):
            return max(local, tw)
        case let (local?, nil):
            return local
        case let (nil, tw?):
            return tw
        default:
            return nil
        }
    }

    /// Prefer security-scoped bookmark, then customEndpoint, then ~/.local/share/muse.
    private func resolveMuseAccess(credentials: ProviderCredential?) -> SecurityScopedCredentialAccess? {
        if let access = SecurityScopedCredentialAccess.resolve(
            credentials: credentials,
            fallbackURL: nil
        ) {
            return access
        }
        let fallback = museDefaultDataHomeURL()
        let sessionsURL = fallback.appendingPathComponent("sessions", isDirectory: true)
        guard FileManager.default.fileExists(atPath: sessionsURL.path) else { return nil }
        return SecurityScopedCredentialAccess(url: fallback, stop: {})
    }
}

/// Default Muse data home (`~/.local/share/muse`), unwrapping macOS container home paths.
func museDefaultDataHomeURL() -> URL {
    let homePath = NSHomeDirectory()
    let realHome: String
    if let range = homePath.range(of: "/Library/Containers/") {
        realHome = String(homePath[..<range.lowerBound])
    } else {
        realHome = homePath
    }
    return URL(fileURLWithPath: realHome, isDirectory: true)
        .appendingPathComponent(".local/share/muse", isDirectory: true)
}

func normalizedMuseDataHomeURL(_ selectedURL: URL) -> URL {
    var url = selectedURL.standardizedFileURL
    if url.lastPathComponent == "session.jsonl" {
        url = url.deletingLastPathComponent()
    }
    if url.path.contains("/sessions/") || url.lastPathComponent == "sessions" {
        while url.lastPathComponent != "sessions", url.pathComponents.count > 1 {
            url = url.deletingLastPathComponent()
        }
        if url.lastPathComponent == "sessions" {
            return url.deletingLastPathComponent()
        }
    }
    if url.lastPathComponent == "muse" {
        return url
    }
    let fm = FileManager.default
    if fm.fileExists(atPath: url.appendingPathComponent("sessions", isDirectory: true).path)
        || fm.fileExists(atPath: url.appendingPathComponent("model-catalog", isDirectory: true).path) {
        return url
    }
    return url.appendingPathComponent("muse", isDirectory: true)
}

func normalizedCurrency(_ value: String?) -> String {
    let normalized = value?.trimmingCharacters(in: .whitespacesAndNewlines).uppercased() ?? ""
    return normalized.isEmpty ? "USD" : normalized
}

func boundedFileData(at url: URL, maximumBytes: Int) -> Data? {
    guard let values = try? url.resourceValues(forKeys: [.fileSizeKey, .isRegularFileKey]),
          values.isRegularFile == true,
          let fileSize = values.fileSize,
          fileSize >= 0,
          fileSize <= maximumBytes else {
        return nil
    }
    return try? Data(contentsOf: url, options: .mappedIfSafe)
}

func positiveDouble(_ value: String?) -> Double? {
    guard let result = nonnegativeDouble(value), result > 0 else { return nil }
    return result
}

func nonnegativeDouble(_ value: String?) -> Double? {
    guard let value else { return nil }
    let cleaned = value
        .replacingOccurrences(of: "$", with: "")
        .replacingOccurrences(of: "GBP", with: "", options: .caseInsensitive)
        .replacingOccurrences(of: "EUR", with: "", options: .caseInsensitive)
        .replacingOccurrences(of: ",", with: "")
        .trimmingCharacters(in: .whitespacesAndNewlines)
    guard let result = Double(cleaned), result.isFinite, result >= 0 else { return nil }
    return result
}
