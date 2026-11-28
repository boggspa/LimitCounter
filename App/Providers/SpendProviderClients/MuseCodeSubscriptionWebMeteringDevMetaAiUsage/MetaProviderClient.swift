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
// MARK: - MetaProviderClient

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
