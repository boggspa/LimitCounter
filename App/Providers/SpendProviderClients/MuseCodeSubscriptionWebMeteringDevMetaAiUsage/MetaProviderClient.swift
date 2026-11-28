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

}






