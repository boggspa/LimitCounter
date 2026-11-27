import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif

// MARK: - Token Plan web metering (Qwen Model Studio / Xiaomi MiMo)

/// The rolling period a token-plan console's single quota meter covers.
///
/// Model Studio moved its Standard plan from a 7-day rolling quota to a
/// monthly one, and serves both vintages from the same Plan Quota card with
/// the same layout — only the heading and the reset date differ. The period
/// therefore has to be read rather than assumed, because it decides the
/// meter's label, which period bucket it lands in, and how far ahead its
/// reset may legitimately fall.
public enum TokenPlanMeterPeriod: String, Sendable, Codable, Equatable {
    case weekly
    case monthly

    /// How far ahead a reset for this period can fall and still be believed.
    ///
    /// The bound is a guard against a subscription *end* date — potentially
    /// years out — being mistaken for the next usage reset, so it sits just
    /// past one full period rather than at a round number.
    var maximumResetLeadTime: TimeInterval {
        switch self {
        case .weekly:  return 8 * 24 * 60 * 60
        case .monthly: return 40 * 24 * 60 * 60
        }
    }
}

/// How a token-plan meter is presented for one period. The label drives both
/// the card's wording and the period bucket it is grouped into, so the two
/// have to agree — a meter labelled "Monthly" but keyed `.weekly` would be
/// filed under Weekly.
public struct TokenPlanWindow: Equatable {
    public let label: String
    public let kind: QuotaWindowKind

    public init(label: String, kind: QuotaWindowKind) {
        self.label = label
        self.kind = kind
    }
}

/// A percent-based plan-quota reading scraped from a token-plan dashboard.
/// These consoles render "Monthly Usage — N% Used" style meters rather than
/// currency balances, so the generic WebBillingClient currency parser does not
/// apply. `meterPeriod` says which rolling window the meter covers, because the
/// same card layout serves both a 7-day and a monthly plan.
public nonisolated struct TokenPlanWebReading: Sendable, Codable {
    public let quotaUsedPercent: Double?
    public let planName: String?
    public let remainingDays: Int?
    public let periodEnd: Date?
    /// Banked usage-limit resets the console offers to redeem ("Reset ⓘ 1
    /// available"); nil when the source did not show the figure.
    public let resetAvailableCount: Int?
    /// The period the meter itself reports, or nil when the source gave no
    /// signal — callers then fall back to the provider's default.
    public let meterPeriod: TokenPlanMeterPeriod?

    public init(
        quotaUsedPercent: Double?,
        planName: String?,
        remainingDays: Int?,
        periodEnd: Date?,
        resetAvailableCount: Int? = nil,
        meterPeriod: TokenPlanMeterPeriod? = nil
    ) {
        self.quotaUsedPercent = quotaUsedPercent
        self.planName = planName
        self.remainingDays = remainingDays
        self.periodEnd = periodEnd
        self.resetAvailableCount = resetAvailableCount
        self.meterPeriod = meterPeriod
    }

    public var isEmpty: Bool {
        quotaUsedPercent == nil && planName == nil && remainingDays == nil && periodEnd == nil
    }
}

public enum TokenPlanResetDatePolicy: Sendable, Equatable {
    case usageResetOnly
    case planEndFallback
}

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

#if os(macOS)
/// Loads the same browser session used during import.
@MainActor
private enum TokenPlanRenderedPageReader {
    static func read(url: URL, cookieHeader: String, resetDatePolicy: TokenPlanResetDatePolicy) async -> TokenPlanWebReading? {
        guard let text = try? await ImportedSessionPageReader.read(url: url, cookieHeader: cookieHeader, isReady: {
            TokenPlanWebClient.parse(html: $0, resetDatePolicy: resetDatePolicy)?.quotaUsedPercent != nil
        }) else { return nil }
        return TokenPlanWebClient.parse(html: text, resetDatePolicy: resetDatePolicy)
    }
}
#endif

public struct QwenProviderClient: ProviderClient {
    public let providerID: ProviderID = .qwen

    public init() {}

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        try await tokenPlanSnapshot(
            providerID: .qwen,
            credentials: credentials,
            dashboardURL: URL(string: "https://modelstudio.console.alibabacloud.com/ap-southeast-1?tab=plan&productCode=p_efm#/efm/subscription/token-plan/personal")!,
            cookieField: SpendProviderCredentialField.qwenCookieHeader,
            resetDatePolicy: .usageResetOnly,
            // The Standard plan's quota is monthly now, so that is the default;
            // an account still on the old rolling window is detected and
            // labelled from the console instead.
            windowLabel: "Monthly Usage",
            windowKind: .monthly,
            defaultPlanName: "Token Plan",
            consoleUsageAPI: .qwenPersonalUsage,
            periodWindows: [
                .monthly: TokenPlanWindow(label: "Monthly Usage", kind: .monthly),
                .weekly: TokenPlanWindow(label: "7-Day Quota", kind: .weekly)
            ]
        )
    }
}

public struct MimoProviderClient: ProviderClient {
    public let providerID: ProviderID = .mimo

    public init() {}

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        try await tokenPlanSnapshot(
            providerID: .mimo,
            credentials: credentials,
            dashboardURL: URL(string: "https://platform.xiaomimimo.com/console/plan-manage")!,
            cookieField: SpendProviderCredentialField.mimoCookieHeader,
            resetDatePolicy: .planEndFallback,
            windowLabel: "Plan Quota",
            windowKind: .monthly,
            defaultPlanName: "MiMo Plan"
        )
    }
}

/// Coordinates for one Model Studio console-gateway API.
///
/// The console reaches its own backend through a CLI gateway that takes the
/// target API as an RPC name. Region and site pick the gateway host and action:
/// `ap-southeast-1` on the international site answers on
/// `bailian-singapore-cs.alibabacloud.com` / `IntlBroadScopeAspnGateway`.
struct TokenPlanConsoleAPI {
    let host: String
    let action: String
    let region: String
    let api: String
    let referer: String

    static let qwenPersonalUsage = TokenPlanConsoleAPI(
        host: "bailian-singapore-cs.alibabacloud.com",
        action: "IntlBroadScopeAspnGateway",
        region: "ap-southeast-1",
        api: "zeldaHttp.apikeyMgr./tokenplan/personal/api/v2/usage",
        referer: "https://modelstudio.console.alibabacloud.com/"
    )

    /// The personal plan's subscription record on the same gateway; the
    /// console's Plan Quota card draws its reset allowance from here.
    static let qwenPersonalSubscription = TokenPlanConsoleAPI(
        host: "bailian-singapore-cs.alibabacloud.com",
        action: "IntlBroadScopeAspnGateway",
        region: "ap-southeast-1",
        api: "zeldaHttp.apikeyMgr./tokenplan/personal/api/v2/subscription",
        referer: "https://modelstudio.console.alibabacloud.com/"
    )

    /// The banked reset cards the Plan Quota card's "{n} available" badge
    /// counts. The badge is the length of this list, not a field on the
    /// subscription record, so this is the authoritative source for it.
    static let qwenPersonalResetCards = TokenPlanConsoleAPI(
        host: "bailian-singapore-cs.alibabacloud.com",
        action: "IntlBroadScopeAspnGateway",
        region: "ap-southeast-1",
        api: "zeldaHttp.apikeyMgr./tokenplan/personal/api/v2/reset-card/list",
        referer: "https://modelstudio.console.alibabacloud.com/"
    )

    var subscriptionSibling: TokenPlanConsoleAPI? {
        api == Self.qwenPersonalUsage.api ? Self.qwenPersonalSubscription : nil
    }

    /// The reset-card list sits beside the usage API the same way.
    var resetCardSibling: TokenPlanConsoleAPI? {
        api == Self.qwenPersonalUsage.api ? Self.qwenPersonalResetCards : nil
    }
}

/// Chooses which failure to report when both token-plan sources missed.
///
/// The kind decides, not the order the sources ran in. A rejected credential is
/// the more useful verdict because the user can act on it, so it wins whichever
/// side it came from; when neither side has one, the page's own error is more
/// specific, since the page is what the user is being asked to look at. Getting
/// this backwards is the bug this replaced: the API's credential rejection used
/// to be thrown from inside the fetch, so the scrape never ran and a readable
/// page was reported as "Parse error: Qwen console session expired".
enum TokenPlanFailureChoice {
    static func preferred(scrape: Error, api: Error?) -> Error {
        if (scrape as? ProviderFetchError)?.isCredentialFailure == true { return scrape }
        if let api, (api as? ProviderFetchError)?.isCredentialFailure == true { return api }
        return scrape
    }
}

/// Reads the Token Plan quota as data instead of scraping the rendered console.
///
/// The console draws its quota meter from this API, and the same session cookie
/// the app already imports authenticates it. Scraping the page for the same
/// number was fragile in a way that could not be fixed by better patterns: the
/// value's position relative to the progress bar's "0% / 100%" axis labels is
/// not stable in flat `innerText`, and the readiness poll driving the refresh
/// would accept an axis label the moment it painted — reporting a confident 0%
/// against a page showing 100%. This returns the figure the console itself uses.
enum TokenPlanConsoleAPIClient {
    /// The `*Percentage` fields are 0-1 fractions, not percentages: the console
    /// renders them as `percentage * 100`, and this account read `1.0` while the
    /// page displayed 100%. The `*ResetTime` fields are epoch milliseconds.
    /// Standard plans report the `per1Month*` pair; older weekly plans report
    /// `per1Week*`. Both live on the same response.
    static func usageReading(
        _ config: TokenPlanConsoleAPI = .qwenPersonalUsage,
        cookieHeader: String
    ) async throws -> TokenPlanWebReading? {
        guard let data = try await requestData(config, cookieHeader: cookieHeader) else { return nil }
        return try parseUsage(data)
    }

    /// Best-effort read of the banked reset count from the subscription
    /// record. The field is undocumented, so the payload is scanned for a key
    /// that pairs "reset" with a count-like word and holds a small integer;
    /// its top-level keys are logged so a renamed field is easy to spot.
    static func resetAvailableCount(
        _ config: TokenPlanConsoleAPI = .qwenPersonalSubscription,
        cookieHeader: String
    ) async throws -> Int? {
        guard let data = try await requestData(config, cookieHeader: cookieHeader) else { return nil }
        return parseResetAvailableCount(data)
    }

    /// Counts the banked resets from the console's own reset-card list, which
    /// is where its "{n} available" badge actually comes from.
    static func resetCardCount(
        _ config: TokenPlanConsoleAPI = .qwenPersonalResetCards,
        cookieHeader: String
    ) async throws -> Int? {
        guard let data = try await requestData(config, cookieHeader: cookieHeader) else { return nil }
        return parseResetCardCount(data)
    }

    static func parseResetAvailableCount(_ data: Data) -> Int? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let envelope = root["data"] as? [String: Any] else { return nil }
        if let succeeded = envelope["success"] as? Bool, !succeeded { return nil }
        guard let dataV2 = envelope["DataV2"] as? [String: Any],
              let body = dataV2["data"] as? [String: Any] else { return nil }
        let payload = (body["data"] as? [String: Any]) ?? body
        print("[TokenPlanConsoleAPI] subscription payload keys: \(payload.keys.sorted())")
        return resetAvailableCount(in: payload)
    }

    /// `insideResetObject` relaxes the key test for the children of an
    /// object that was itself named for resets (`resetInfo.availableTimes`).
    static func resetAvailableCount(
        in payload: [String: Any],
        depth: Int = 0,
        insideResetObject: Bool = false
    ) -> Int? {
        let countWords = ["count", "times", "remain", "avail", "num", "quantity", "left"]
        for key in payload.keys.sorted() {
            let lowered = key.lowercased()
            guard insideResetObject || lowered.contains("reset"),
                  countWords.contains(where: { lowered.contains($0) }),
                  let number = numericValue(payload[key]),
                  number >= 0, number <= 50, number == number.rounded() else {
                continue
            }
            return Int(number)
        }
        guard depth < 2 else { return nil }
        for key in payload.keys.sorted() {
            if let nested = payload[key] as? [String: Any],
               let count = resetAvailableCount(
                   in: nested,
                   depth: depth + 1,
                   insideResetObject: insideResetObject || key.lowercased().contains("reset")
               ) {
                return count
            }
        }
        return nil
    }

    private static func requestData(
        _ config: TokenPlanConsoleAPI,
        cookieHeader: String
    ) async throws -> Data? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = config.host
        components.path = "/cli/api.json"
        components.queryItems = [
            URLQueryItem(name: "action", value: config.action),
            URLQueryItem(name: "product", value: "sfm_bailian"),
            URLQueryItem(name: "api", value: config.api)
        ]
        guard let url = components.url else { return nil }

        let params: [String: Any] = [
            "Api": config.api,
            "V": "1.0",
            "Data": [
                "cornerstoneParam": [
                    "protocol": "V2",
                    "console": "ONE_CONSOLE",
                    "productCode": "p_efm",
                    "switchUserType": 3,
                    "consoleSite": "BAILIAN_ALIYUN"
                ]
            ]
        ]
        guard let paramsData = try? JSONSerialization.data(withJSONObject: params),
              let paramsJSON = String(data: paramsData, encoding: .utf8) else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        // The gateway is a different host from the console page that normally
        // calls it, so it sees these as cross-origin and expects both.
        request.setValue("https://modelstudio.console.alibabacloud.com", forHTTPHeaderField: "Origin")
        request.setValue(config.referer, forHTTPHeaderField: "Referer")
        request.httpBody = formEncodedBody(["params": paramsJSON, "region": config.region])

        // Cookie-inert: the console rotates session cookies, and the shared jar
        // would shadow the imported Keychain header on every later request.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return nil }
        guard (200...299).contains(http.statusCode) else {
            if http.statusCode == 401 || http.statusCode == 403 {
                throw ProviderFetchError.credentialExpired("Qwen console session expired. Reconnect the browser session.")
            }
            return nil
        }

        return data
    }

    static func parseUsage(_ data: Data) throws -> TokenPlanWebReading? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let envelope = root["data"] as? [String: Any] else { return nil }

        if let succeeded = envelope["success"] as? Bool, !succeeded {
            let code = (envelope["errorCode"] as? String) ?? ""
            // The gateway reports an expired console session in the body, not
            // the status code.
            if code.localizedCaseInsensitiveContains("NotLogined") {
                throw ProviderFetchError.credentialExpired("Qwen console session expired. Reconnect the browser session.")
            }
            throw ProviderFetchError.parsingError("Model Studio console API error\(code.isEmpty ? "" : ": \(code)")")
        }

        guard let dataV2 = envelope["DataV2"] as? [String: Any],
              let body = dataV2["data"] as? [String: Any],
              let payload = body["data"] as? [String: Any] else { return nil }

        // One response carries every period the plan has ever used, and the
        // console renders exactly one of them: the weekly pair when
        // `per1WeekPercentage` is a number, the monthly pair otherwise. Mirror
        // that rather than preferring whichever key is present, so a reset
        // timestamp left behind by an older plan shape cannot drag a monthly
        // account back onto the weekly meter — and so the app and the page
        // can never disagree about which figure is being shown.
        let weeklyFraction = numericValue(payload["per1WeekPercentage"])
        let period: TokenPlanMeterPeriod = weeklyFraction != nil ? .weekly : .monthly
        let fraction = weeklyFraction ?? numericValue(payload["per1MonthPercentage"])
        let resetMilliseconds = numericValue(
            payload[period == .weekly ? "per1WeekResetTime" : "per1MonthResetTime"]
        )

        let usedPercent = fraction.map { min(max($0 * 100, 0), 100) }
        let periodEnd = resetMilliseconds.map { Date(timeIntervalSince1970: $0 / 1000) }

        guard usedPercent != nil || periodEnd != nil else { return nil }
        return TokenPlanWebReading(
            quotaUsedPercent: usedPercent,
            planName: nil,
            remainingDays: nil,
            periodEnd: periodEnd,
            meterPeriod: period
        )
    }

    /// Counts the banked resets the console's "{n} available" badge is drawn
    /// from. The badge is the length of the `result` array on `reset-card/list`
    /// — not a field on the subscription record — so a missing or renamed
    /// count there is expected rather than a parse failure.
    static func parseResetCardCount(_ data: Data) -> Int? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let envelope = root["data"] as? [String: Any] else { return nil }
        if let succeeded = envelope["success"] as? Bool, !succeeded { return nil }
        guard let dataV2 = envelope["DataV2"] as? [String: Any],
              let body = dataV2["data"] as? [String: Any] else { return nil }
        let payload = (body["data"] as? [String: Any]) ?? body
        if let cards = payload["result"] as? [Any] { return cards.count }
        if let cards = body["result"] as? [Any] { return cards.count }
        if let cards = payload["result"] as? [String: Any], let total = numericValue(cards["total"]) {
            return Int(total)
        }
        print("[TokenPlanConsoleAPI] reset-card payload keys: \(payload.keys.sorted())")
        return nil
    }

    private static func numericValue(_ value: Any?) -> Double? {
        if let v = value as? Double { return v }
        if let v = value as? Int { return Double(v) }
        if let v = value as? NSNumber { return v.doubleValue }
        if let v = value as? String { return Double(v) }
        return nil
    }

    private static func formEncodedBody(_ fields: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encoded = fields
            .map { key, value in
                let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
                let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
                return "\(k)=\(v)"
            }
            .sorted()
            .joined(separator: "&")
        return Data(encoded.utf8)
    }
}

/// Shared assembly for percent-based token-plan consoles: the console's own API
/// first, then the rendered page, then the manual percent anchor entered in
/// Settings.
private func tokenPlanSnapshot(
    providerID: ProviderID,
    credentials: ProviderCredential?,
    dashboardURL: URL,
    cookieField: String,
    resetDatePolicy: TokenPlanResetDatePolicy,
    windowLabel: String,
    windowKind: QuotaWindowKind,
    defaultPlanName: String,
    consoleUsageAPI: TokenPlanConsoleAPI? = nil,
    /// Per-period presentation, consulted when the console reports which
    /// period its meter covers. Empty means the meter keeps `windowLabel` and
    /// `windowKind` whatever the console says — the right behaviour for a
    /// console with only one period, and what MiMo relies on.
    periodWindows: [TokenPlanMeterPeriod: TokenPlanWindow] = [:]
) async throws -> QuotaSnapshot {
    let now = Date()
    let fields = credentials?.extraFields ?? [:]
    let webCookie = fields[cookieField]
    let defaultMeterPeriod: TokenPlanMeterPeriod = windowKind == .monthly ? .monthly : .weekly
    let cachedReading = cachedTokenPlanReading(
        from: fields,
        resetDatePolicy: resetDatePolicy,
        defaultMeterPeriod: defaultMeterPeriod,
        now: now
    )
    let endpoint = BrowserSessionRefreshPolicy.validatedURL(fields[SpendProviderCredentialField.browserSessionURL], fallback: dashboardURL)
    let browserResult: BrowserMeterResult<TokenPlanWebReading>?
    if let webCookie, !webCookie.isEmpty {
        browserResult = await BrowserMeterRefreshStore.shared.read(
            url: endpoint,
            sessionID: fields[SpendProviderCredentialField.browserSessionID] ?? webCookie,
            initial: cachedReading,
            initialAt: ProviderDateParser.parse(fields[SpendProviderCredentialField.tokenPlanCachedAt]),
            interval: 5 * 60,
            failureInterval: 15 * 60,
            now: now
        ) {
            // Prefer the console's own API. It returns the same figure the
            // page renders, without depending on where the meter's value sits
            // in the rendered text.
            //
            // A rejection here must not be fatal, though. The gateway drops
            // the imported cookie long before the browser session it was
            // taken from does, and throwing used to end the fetch outright —
            // so the scrape below never ran and a page that still read fine
            // surfaced as "Parse error: Qwen console session expired". The
            // API's verdict is kept and rethrown only if the scrape fails too.
            var apiFailure: Error?
            if let consoleUsageAPI {
                do {
                    if let apiReading = try await TokenPlanConsoleAPIClient.usageReading(
                        consoleUsageAPI,
                        cookieHeader: webCookie
                    ) {
                        // The API carries the quota and its reset, not the
                        // plan metadata, so keep whatever the last page read
                        // established. The banked reset count is read
                        // separately, and rarely.
                        let resetAvailableCount = await TokenPlanResetAvailabilityReader.availableCount(
                            providerID: providerID,
                            pageURL: endpoint,
                            cookieHeader: webCookie,
                            subscriptionAPI: consoleUsageAPI.subscriptionSibling,
                            resetCardAPI: consoleUsageAPI.resetCardSibling,
                            now: now
                        )
                        return TokenPlanWebReading(
                            quotaUsedPercent: apiReading.quotaUsedPercent,
                            planName: cachedReading?.planName,
                            remainingDays: cachedReading?.remainingDays,
                            periodEnd: apiReading.periodEnd ?? cachedReading?.periodEnd,
                            resetAvailableCount: resetAvailableCount,
                            meterPeriod: apiReading.meterPeriod ?? cachedReading?.meterPeriod
                        )
                    }
                    // A nil reading is not a failure worth rethrowing: the API
                    // simply had nothing to say, and the scrape is the better
                    // source.
                } catch {
                    apiFailure = error
                    print("[TokenPlanConsoleAPI] usage read failed, falling back to the rendered page: \(error.localizedDescription)")
                }
            }

            do {
                #if os(macOS)
                let text = try await ImportedSessionPageReader.read(url: endpoint, cookieHeader: webCookie) {
                    TokenPlanWebClient.parse(html: $0, resetDatePolicy: resetDatePolicy)?.quotaUsedPercent != nil
                }
                guard let reading = TokenPlanWebClient.parse(html: text, resetDatePolicy: resetDatePolicy) else {
                    throw ProviderFetchError.parsingError("No token-plan meters found.")
                }
                return reading
                #else
                guard let reading = await TokenPlanWebClient(baseURL: endpoint, resetDatePolicy: resetDatePolicy).fetch(cookieHeader: webCookie) else {
                    throw ProviderFetchError.credentialExpired("Reconnect the browser session on your Mac.")
                }
                return reading
                #endif
            } catch {
                throw TokenPlanFailureChoice.preferred(scrape: error, api: apiFailure)
            }
        }
    } else {
        browserResult = nil
    }
    if let failure = browserResult?.failureError { throw failure }
    let webReading = browserResult?.value

    // The period is read from the console rather than assumed. Model Studio
    // serves both its old 7-day meter and its current monthly one from the
    // same Plan Quota card, and the two belong in different period buckets —
    // a monthly meter filed under Weekly also gets its reset rejected, because
    // next month's boundary is further out than a weekly reset may be.
    let meterPeriod = webReading?.meterPeriod
        ?? cachedReading?.meterPeriod
        ?? defaultMeterPeriod
    let meterWindow = periodWindows[meterPeriod]
        ?? TokenPlanWindow(label: windowLabel, kind: windowKind)

    let usedPercent = webReading?.quotaUsedPercent
        ?? cachedReading?.quotaUsedPercent
        ?? nonnegativePercent(fields[SpendProviderCredentialField.manualWeeklyUsedPercent])
    let planName = webReading?.planName
        ?? cachedReading?.planName
        ?? fields[SpendProviderCredentialField.manualPlanName]?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
        ?? defaultPlanName
    let resetAt = acceptedTokenPlanResetDate(
        webReading?.periodEnd,
        policy: resetDatePolicy,
        meterPeriod: meterPeriod,
        now: now
    ) ?? acceptedTokenPlanResetDate(
        cachedReading?.periodEnd,
        policy: resetDatePolicy,
        meterPeriod: meterPeriod,
        now: now
    ) ?? acceptedTokenPlanResetDate(
        ProviderDateParser.parse(fields[SpendProviderCredentialField.manualResetAt]),
        policy: resetDatePolicy,
        meterPeriod: meterPeriod,
        now: now
    )

    var windows: [QuotaWindow] = []
    var stats: [QuotaStat] = []
    if let usedPercent {
        windows.append(
            QuotaWindow(
                label: meterWindow.label,
                windowKind: meterWindow.kind,
                used: usedPercent,
                total: 100,
                resetDate: resetAt,
                unit: "%",
                subtitle: webReading?.quotaUsedPercent != nil
                    ? browserResult?.sourceDescription
                    : cachedReading?.quotaUsedPercent != nil
                        ? "Captured from the imported browser session"
                        : "Manual anchor — update after each dashboard check"
            )
        )
    }
    if let remainingDays = webReading?.remainingDays {
        stats.append(
            QuotaStat(
                label: "Remaining days",
                value: Double(remainingDays),
                unit: "days",
                subtitle: "Plan renewal countdown"
            )
        )
    }

    if webCookie?.isEmpty == true || (webCookie == nil && usedPercent == nil) {
        throw ProviderFetchError.notConfigured
    }
    if windows.isEmpty {
        throw ProviderFetchError.parsingError(
            "Signed-in token plan page loaded but no quota meter was found (page layout may have changed, or the session expired)."
        )
    }

    let observedAt = browserResult?.fetchedAt ?? now
    let resetCredits = webReading?.resetAvailableCount.map { count in
        QuotaResetCreditSummary(
            availableCount: count,
            redeemHint: "Redeem it from the Plan Quota card in the Model Studio console.",
            observedAt: observedAt
        )
    }

    return QuotaSnapshot(
        providerID: providerID,
        displayName: providerID.snapshotDisplayName,
        planName: planName,
        windows: windows,
        stats: stats,
        fetchState: .success,
        fetchedAt: browserResult?.fetchedAt
            ?? (webCookie == nil ? now : ProviderDateParser.parse(fields[SpendProviderCredentialField.tokenPlanCachedAt]) ?? .distantPast),
        resetCredits: resetCredits
    )
}

/// Reads the banked reset count Model Studio shows on its Plan Quota card
/// ("Reset ⓘ 1 available") at a slower cadence than the meter itself: the
/// reset-card list first, then the subscription record, then the rendered
/// page. A successful read is good for half an hour, a miss is retried after
/// ten minutes.
enum TokenPlanResetAvailabilityReader {
    private static let refreshInterval: TimeInterval = 30 * 60
    private static let retryInterval: TimeInterval = 10 * 60
    private static let appGroupID = "group.com.chrisizatt.LLMUsageCounter"

    private struct Cache: Codable {
        let count: Int?
        let checkedAt: Date
    }

    static func availableCount(
        providerID: ProviderID,
        pageURL: URL,
        cookieHeader: String,
        subscriptionAPI: TokenPlanConsoleAPI?,
        resetCardAPI: TokenPlanConsoleAPI? = nil,
        now: Date = Date()
    ) async -> Int? {
        let key = "\(providerID.rawValue).resetAvailability.v1"
        let defaults = UserDefaults(suiteName: appGroupID) ?? .standard
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let cached = defaults.data(forKey: key).flatMap { try? decoder.decode(Cache.self, from: $0) }
        if let cached {
            let interval = cached.count == nil ? retryInterval : refreshInterval
            if now.timeIntervalSince(cached.checkedAt) < interval {
                return cached.count
            }
        }

        var count: Int?
        // The badge counts the reset-card list, so ask for that first. The
        // subscription scan stays as a fallback because its field name was
        // never confirmed against the live payload.
        if let resetCardAPI {
            let cards = try? await TokenPlanConsoleAPIClient.resetCardCount(resetCardAPI, cookieHeader: cookieHeader)
            // Only a positive count is trusted. This endpoint's request shape
            // has not been confirmed against a live capture, so an empty list
            // may mean "no params" rather than "no banked resets" — and a
            // confident zero would skip the two sources that do work and hide
            // the pill for the next half hour.
            count = (cards ?? 0) > 0 ? cards : nil
        }
        if count == nil, let subscriptionAPI {
            count = try? await TokenPlanConsoleAPIClient.resetAvailableCount(subscriptionAPI, cookieHeader: cookieHeader)
        }
        #if os(macOS)
        if count == nil {
            let text = try? await ImportedSessionPageReader.read(url: pageURL, cookieHeader: cookieHeader) { html in
                let reading = TokenPlanWebClient.parse(html: html, resetDatePolicy: .usageResetOnly)
                return reading?.resetAvailableCount != nil || reading?.quotaUsedPercent != nil
            }
            count = text.flatMap { TokenPlanWebClient.parse(html: $0, resetDatePolicy: .usageResetOnly)?.resetAvailableCount }
        }
        #endif

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if let data = try? encoder.encode(Cache(count: count, checkedAt: now)) {
            defaults.set(data, forKey: key)
        }
        print("[TokenPlanResetAvailability] \(providerID.rawValue): \(count.map(String.init) ?? "unknown") banked reset(s)")
        return count ?? cached?.count
    }
}

private func cachedTokenPlanReading(
    from fields: [String: String],
    resetDatePolicy: TokenPlanResetDatePolicy,
    defaultMeterPeriod: TokenPlanMeterPeriod,
    now: Date
) -> TokenPlanWebReading? {
    let usedPercent = nonnegativePercent(fields[SpendProviderCredentialField.tokenPlanCachedUsedPercent])
    let planName = normalizedTokenPlanName(
        fields[SpendProviderCredentialField.tokenPlanCachedPlanName]
    )
    // The recorded period, if the import saw one. A reading cached before the
    // period was recorded keeps nil rather than being stamped with the
    // provider's default: that default can change — Qwen's just did — and a
    // fabricated period is indistinguishable from an observed one downstream.
    // The reset window below still falls back to the default, because capping a
    // monthly plan's cached reset at eight days would silently drop it.
    let recordedPeriod = fields[SpendProviderCredentialField.tokenPlanCachedMeterPeriod]
        .flatMap(TokenPlanMeterPeriod.init(rawValue:))
    let periodEnd = acceptedTokenPlanResetDate(
        ProviderDateParser.parse(fields[SpendProviderCredentialField.tokenPlanCachedResetAt]),
        policy: resetDatePolicy,
        meterPeriod: recordedPeriod ?? defaultMeterPeriod,
        now: now
    )
    let reading = TokenPlanWebReading(
        quotaUsedPercent: usedPercent,
        planName: planName,
        remainingDays: nil,
        periodEnd: periodEnd,
        meterPeriod: recordedPeriod
    )
    return reading.isEmpty ? nil : reading
}

private func acceptedTokenPlanResetDate(
    _ candidate: Date?,
    policy: TokenPlanResetDatePolicy,
    meterPeriod: TokenPlanMeterPeriod,
    now: Date
) -> Date? {
    guard let candidate else { return nil }
    guard policy == .usageResetOnly else { return candidate }
    let latestBelievableReset = now.addingTimeInterval(meterPeriod.maximumResetLeadTime)
    return candidate > now && candidate <= latestBelievableReset ? candidate : nil
}

private func normalizedTokenPlanName(_ value: String?) -> String? {
    guard var name = value?.trimmingCharacters(in: .whitespacesAndNewlines),
          !name.isEmpty else {
        return nil
    }
    while name.range(
        of: #"\bPlan\s+Plan$"#,
        options: [.regularExpression, .caseInsensitive]
    ) != nil {
        name = name.replacingOccurrences(
            of: #"\s+Plan$"#,
            with: "",
            options: [.regularExpression, .caseInsensitive]
        )
    }
    return name.isEmpty ? nil : name
}

func nonnegativePercent(_ value: String?) -> Double? {
    guard let result = nonnegativeDouble(value), result <= 100 else { return nil }
    return result
}

