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
// MARK: - tokenPlanSnapshot

/// Shared assembly for percent-based token-plan consoles: the console's own API
/// first, then the rendered page, then the manual percent anchor entered in
/// Settings.
func tokenPlanSnapshot(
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

func cachedTokenPlanReading(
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

func acceptedTokenPlanResetDate(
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

func normalizedTokenPlanName(_ value: String?) -> String? {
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
