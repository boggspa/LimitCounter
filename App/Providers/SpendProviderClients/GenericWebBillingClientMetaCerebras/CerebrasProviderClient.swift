import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - CerebrasProviderClient

public struct CerebrasProviderClient: ProviderClient {
    public let providerID: ProviderID = .cerebras

    public init() {}

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        let now = Date()
        let fields = credentials?.extraFields ?? [:]
        let access = SecurityScopedCredentialAccess.resolve(credentials: credentials)
        defer { access?.stop() }
        let csv = access.flatMap { access in
            latestCSV(at: access.url).flatMap { url in
                boundedFileData(at: url, maximumBytes: 16 * 1_024 * 1_024)
                    .flatMap { CerebrasCSVUsageParser.parse(data: $0) }
            }
        }
        let webCookie = fields[SpendProviderCredentialField.cerebrasCookieHeader]
        let browserResult: BrowserMeterResult<WebBillingReading>?
        if let webCookie, !webCookie.isEmpty {
            let endpoint = BrowserSessionRefreshPolicy.validatedURL(
                fields[SpendProviderCredentialField.browserSessionURL],
                // Org-agnostic on purpose: the fallback used to embed the
                // maintainer's own org id, so a user without an override was
                // pointed at someone else's account. `validatedURL` matches on
                // host only, so an override saved before this change still wins.
                fallback: URL(string: "https://cloud.cerebras.ai/platform/billing")!
            )
            browserResult = await BrowserMeterRefreshStore.shared.read(
                url: endpoint,
                sessionID: fields[SpendProviderCredentialField.browserSessionID] ?? webCookie,
                initial: cachedCerebrasWebBillingReading(from: fields),
                initialAt: ProviderDateParser.parse(fields[SpendProviderCredentialField.cerebrasCachedAt]),
                interval: 5 * 60,
                failureInterval: 15 * 60,
                now: now,
                fetch: {
                    #if os(macOS)
                    let text = try await ImportedSessionPageReader.read(url: endpoint, cookieHeader: webCookie) {
                        WebBillingClient.parse(html: $0, now: now)?.balance != nil
                    }
                    guard let reading = WebBillingClient.parse(html: text, now: now) else {
                        throw ProviderFetchError.parsingError("Cerebras billing balance unavailable.")
                    }
                    return reading
                    #else
                    throw ProviderFetchError.credentialExpired("Reconnect Cerebras in the browser on your Mac.")
                    #endif
                }
            )
        } else {
            browserResult = nil
        }
        if let failure = browserResult?.failureError { throw failure }
        let webReading = browserResult?.value ?? cachedCerebrasWebBillingReading(from: fields)

        let purchased = positiveDouble(credentials?.normalizedAccountIdentifier)
             ?? positiveDouble(fields[SpendProviderCredentialField.manualAllowance])
         // Web reading overrides manual current balance when present.
        let current = webReading?.balance
             ?? nonnegativeDouble(fields[SpendProviderCredentialField.manualCurrentBalance])
        let manualCurrency = webReading?.currency
             ?? normalizedCurrency(fields[SpendProviderCredentialField.manualCurrency])
        let taskWraith = TaskWraithSpendReader.read(provider: .cerebras)
        let budgetUSD = ProviderMonthlyBudgetStore.nonisolatedBudgetUSD(for: .cerebras)
        var windows: [QuotaWindow] = []
        var balances: [QuotaBalance] = []

        if let csv {
            let isCurrentMonth = isCurrentCalendarMonthReport(csv, now: now)
            let reportBudget = csv.currency == "USD" && isCurrentMonth ? budgetUSD : nil
            windows.append(
                QuotaWindow(
                    label: "Imported cost",
                    windowKind: isCurrentMonth ? .monthly : .custom,
                    used: csv.cost,
                    total: reportBudget,
                    unit: csv.currency,
                    subtitle: "Official Cerebras Analytics CSV"
                )
            )
        }
        if let purchased, let current {
            windows.append(
                QuotaWindow(
                    label: "Credit used",
                    windowKind: .custom,
                    used: max(purchased - current, 0),
                    total: purchased,
                    unit: manualCurrency,
                    subtitle: browserResult?.sourceDescription ?? "Manual billing anchor"
                )
            )
        }
        if let current {
            balances.append(
                QuotaBalance(
                    label: "Current balance",
                    amount: current,
                    unit: manualCurrency,
                    subtitle: browserResult?.sourceDescription
                        ?? (webReading?.balance != nil ? "Captured at import" : "Manual billing anchor")
                )
            )
        }
        if windows.isEmpty, let estimated = taskWraith?.currentMonthCostUSD, estimated > 0 {
            windows.append(
                QuotaWindow(
                    label: "TaskWraith estimate",
                    windowKind: .monthly,
                    used: estimated,
                    total: budgetUSD,
                    unit: "USD",
                    subtitle: "API-price estimate, not vendor billing"
                )
            )
        }

        guard !windows.isEmpty || !balances.isEmpty || taskWraith != nil else {
            throw ProviderFetchError.notConfigured
        }
        return QuotaSnapshot(
            providerID: .cerebras,
            displayName: ProviderID.cerebras.snapshotDisplayName,
            planName: fields[SpendProviderCredentialField.manualPlanName] ?? "Cloud",
            windows: windows,
            stats: taskWraith.map {
                [QuotaStat(label: "TaskWraith 35D estimate", value: $0.last35DaysCostUSD, unit: "USD", subtitle: "Not vendor billing")]
            } ?? [],
            balances: balances,
            events: taskWraith?.events ?? [],
            analyticsBuckets: csv?.analyticsBuckets ?? taskWraith?.analyticsBuckets ?? [],
            fetchState: .success,
            fetchedAt: browserResult?.fetchedAt ?? (webCookie == nil ? now
                : ProviderDateParser.parse(fields[SpendProviderCredentialField.cerebrasCachedAt]) ?? .distantPast)
        )
    }

    private func latestCSV(at selectedURL: URL) -> URL? {
        if selectedURL.pathExtension.lowercased() == "csv" { return selectedURL }
        guard let files = try? FileManager.default.contentsOfDirectory(
            at: selectedURL,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return nil }
        return files
            .filter { $0.pathExtension.lowercased() == "csv" }
            .sorted {
                let lhs = (try? $0.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                let rhs = (try? $1.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast
                return lhs > rhs
            }
            .first
    }

    private func isCurrentCalendarMonthReport(_ report: CerebrasCSVUsageSummary, now: Date) -> Bool {
        guard let periodStart = report.periodStart, let periodEnd = report.periodEnd else { return false }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        guard let monthStart = calendar.date(
            from: calendar.dateComponents([.year, .month], from: now)
        ), let nextMonth = calendar.date(byAdding: .month, value: 1, to: monthStart) else {
            return false
        }
        return periodStart >= monthStart && periodEnd < nextMonth
    }
}

