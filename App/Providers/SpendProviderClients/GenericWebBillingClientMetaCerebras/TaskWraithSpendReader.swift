import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif

// MARK: - Generic Web Billing Client (Meta / Cerebras)

/// A balance reading scraped from a provider's billing page. `balance` is the
/// current available credit; `spend` is the billing-period spend when the page
/// exposes it; `periodEnd` is the next reset when the page exposes it.
// MARK: - TaskWraithSpendReader

enum TaskWraithSpendReader {
    private struct Record: Decodable {
        let provider: String?
        let model: String?
        let timestamp: Double?
        let inputTokens: Double?
        let outputTokens: Double?
        let cacheReadInputTokens: Double?
        let cacheCreationInputTokens: Double?
        let usageKind: String?

        enum CodingKeys: String, CodingKey {
            case provider, model, timestamp, inputTokens, outputTokens
            case cacheReadInputTokens, cacheCreationInputTokens, usageKind
        }
    }

    private struct Rate {
        let input: Double
        let output: Double
        let cachedInput: Double
    }

    private struct DailyKey: Hashable {
        let date: Date
        let model: String
    }

    private struct DailyValue {
        var input = 0.0
        var output = 0.0
        var cached = 0.0
        var requests = 0.0
        var cost = 0.0
    }

    static func read(provider: ProviderID, now: Date = Date()) -> TaskWraithSpendSummary? {
        guard let scoped = AGBenchBookmarkStore.startAccess() else { return nil }
        defer { scoped.stop() }
        let fileURL = scoped.url.lastPathComponent == "usage.json"
            ? scoped.url
            : scoped.url.appendingPathComponent("usage.json")
        guard let data = boundedFileData(at: fileURL, maximumBytes: 32 * 1_024 * 1_024) else {
            return nil
        }
        return parse(data: data, provider: provider, now: now)
    }

    static func parse(data: Data, provider: ProviderID, now: Date = Date()) -> TaskWraithSpendSummary? {
        guard provider == .deepseek || provider == .cerebras || provider == .meta,
              let records = try? JSONDecoder().decode([Record].self, from: data) else { return nil }

        let cutoff = now.addingTimeInterval(-35 * 86_400)
        var daily: [DailyKey: DailyValue] = [:]
        var events: [UsageEvent] = []
        let isMeta = provider == .meta
        for record in records {
            let timestampMs = record.timestamp
            let timestamp: Date
            let model: String
            let input: Double
            let output: Double
            let cached: Double
            let cacheCreation: Double
            let cost: Double

            if isMeta {
                guard record.provider?.lowercased() == "muse",
                      let timestampMs else { continue }
                if record.usageKind?.lowercased() == "reset_hint" { continue }
                timestamp = Date(timeIntervalSince1970: timestampMs / 1_000)
                guard timestamp >= cutoff else { continue }
                model = record.model?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
                    ?? "muse-spark-1.2"
                input = max(record.inputTokens ?? 0, 0)
                output = max(record.outputTokens ?? 0, 0)
                cached = max(record.cacheReadInputTokens ?? 0, 0)
                cacheCreation = max(record.cacheCreationInputTokens ?? 0, 0)
                let home = museDefaultDataHomeURL()
                let rate = MuseModelCatalogRateLoader.load(from: home, modelId: model)
                    ?? MuseModelRate.defaultRate(for: model)
                cost = MuseCostEstimator.estimateUSD(
                    input: input,
                    output: output,
                    cacheRead: cached,
                    cacheCreation: cacheCreation,
                    rate: rate
                )
            } else {
                guard record.provider?.lowercased() == "pi",
                      let lowered = record.model?.lowercased(),
                      lowered.hasPrefix(provider == .deepseek ? "deepseek/" : "cerebras/"),
                      let timestampMs,
                      let rate = rate(for: lowered) else { continue }
                timestamp = Date(timeIntervalSince1970: timestampMs / 1_000)
                guard timestamp >= cutoff else { continue }
                model = lowered
                input = max(record.inputTokens ?? 0, 0)
                output = max(record.outputTokens ?? 0, 0)
                cached = max(record.cacheReadInputTokens ?? 0, 0)
                cacheCreation = max(record.cacheCreationInputTokens ?? 0, 0)
                cost = (input + cacheCreation) / 1_000_000 * rate.input
                    + output / 1_000_000 * rate.output
                    + cached / 1_000_000 * rate.cachedInput
            }

            let dayCalendar = isMeta ? Calendar.current : utcCalendar
            let date = dayCalendar.startOfDay(for: timestamp)
            let key = DailyKey(date: date, model: model)
            var value = daily[key] ?? DailyValue()
            value.input += isMeta ? input : input + cacheCreation
            value.output += output
            value.cached += cached
            value.requests += 1
            value.cost += cost
            daily[key] = value
            let tokenTotal = input + output + cached + (isMeta ? 0 : cacheCreation)
            events.append(
                UsageEvent(
                    timestamp: timestamp,
                    tokens: tokenTotal > 0 ? tokenTotal : nil,
                    model: model,
                    type: .telemetry
                )
            )
        }

        guard !daily.isEmpty else { return nil }
        let bucketCalendar = isMeta ? Calendar.current : utcCalendar
        let note = isMeta
            ? "Muse session tokens × catalog rates"
            : "TaskWraith tokens priced with vendor rates checked 2026-08-01"
        let buckets = daily.map { key, value in
            UsageAnalyticsBucket(
                startDate: key.date,
                endDate: bucketCalendar.date(byAdding: .day, value: 1, to: key.date)
                    ?? key.date.addingTimeInterval(86_400),
                model: key.model,
                inputTokens: value.input,
                outputTokens: value.output,
                cachedInputTokens: value.cached,
                requests: value.requests,
                costUSD: value.cost,
                source: .localEstimate,
                note: note
            )
        }.sorted { $0.startDate > $1.startDate }
        // Meta soft $15 budget matches TaskWraith: local calendar month, not UTC.
        let monthCalendar = isMeta ? Calendar.current : utcCalendar
        let monthStart = monthCalendar.date(
            from: monthCalendar.dateComponents([.year, .month], from: now)
        ) ?? monthCalendar.startOfDay(for: now)
        return TaskWraithSpendSummary(
            currentMonthCostUSD: buckets
                .filter { $0.startDate >= monthStart }
                .compactMap(\.costUSD)
                .reduce(0, +),
            last35DaysCostUSD: buckets.compactMap(\.costUSD).reduce(0, +),
            events: events.sorted { $0.timestamp > $1.timestamp },
            analyticsBuckets: buckets
        )
    }

    private static func rate(for model: String) -> Rate? {
        switch model {
        case "deepseek/deepseek-v4-flash":
            return Rate(input: 0.14, output: 0.28, cachedInput: 0.0028)
        case "deepseek/deepseek-v4-pro":
            return Rate(input: 0.435, output: 0.87, cachedInput: 0.003625)
        case "cerebras/gpt-oss-120b":
            return Rate(input: 0.35, output: 0.75, cachedInput: 0.35)
        case "cerebras/zai-glm-4.7":
            return Rate(input: 2.25, output: 2.75, cachedInput: 2.25)
        default:
            return nil
        }
    }

    private static var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return calendar
    }
}

public struct DeepSeekProviderClient: ProviderClient {
    public let providerID: ProviderID = .deepseek
    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        guard let token = credentials?.normalizedAccessToken, !token.isEmpty else {
            throw ProviderFetchError.notConfigured
        }
        let endpoint = credentials?.normalizedCustomEndpoint ?? "https://api.deepseek.com/user/balance"
        guard let url = URL(string: endpoint) else {
            throw ProviderFetchError.parsingError("Invalid DeepSeek balance endpoint")
        }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ProviderFetchError.networkError(underlying: URLError(.badServerResponse))
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            throw ProviderFetchError.credentialExpired("DeepSeek rejected the API key.")
        }
        if http.statusCode == 429 {
            throw ProviderFetchError.rateLimited
        }
        guard (200..<300).contains(http.statusCode) else {
            throw ProviderFetchError.parsingError("DeepSeek returned HTTP \(http.statusCode).")
        }
        guard data.count <= 1_048_576 else {
            throw ProviderFetchError.parsingError("DeepSeek returned an unexpectedly large balance response.")
        }
        guard let balance = DeepSeekBalanceParser.parse(data: data) else {
            throw ProviderFetchError.parsingError("DeepSeek returned no readable balance.")
        }

        let currency = normalizedCurrency(balance.currency)
        let fields = credentials?.extraFields ?? [:]
        let totalTopUp = positiveDouble(fields[SpendProviderCredentialField.manualTopUpTotal])
        let creditUsed = DeepSeekTopUpMeter.creditUsed(
            totalTopUp: totalTopUp,
            currentBalance: balance.totalBalance
        )
        let observed = DeepSeekObservedSpendStore.record(balance: balance.totalBalance, currency: currency)
        let taskWraith = TaskWraithSpendReader.read(provider: .deepseek)
        let budget = currency == "USD"
            ? ProviderMonthlyBudgetStore.nonisolatedBudgetUSD(for: .deepseek)
            : nil
        var windows: [QuotaWindow] = []
        if let totalTopUp, let creditUsed {
            windows.append(
                QuotaWindow(
                    label: "Credit used",
                    windowKind: .custom,
                    used: creditUsed,
                    total: totalTopUp,
                    unit: currency,
                    subtitle: "Configured top-ups minus official remaining balance"
                )
            )
        } else {
            windows.append(
                QuotaWindow(
                    label: "Available balance",
                    windowKind: .custom,
                    used: balance.totalBalance,
                    unit: currency,
                    subtitle: "Official DeepSeek balance API"
                )
            )
        }
        if observed == 0, let estimated = taskWraith?.currentMonthCostUSD, estimated > 0 {
            windows.append(
                QuotaWindow(
                    label: "TaskWraith estimate",
                    windowKind: .monthly,
                    used: estimated,
                    total: budget,
                    unit: "USD",
                    subtitle: "Optional local token-price estimate"
                )
            )
        }

        return QuotaSnapshot(
            providerID: .deepseek,
            displayName: ProviderID.deepseek.snapshotDisplayName,
            planName: "API Credits",
            windows: windows,
            stats: taskWraith.map {
                [QuotaStat(label: "TaskWraith 35D estimate", value: $0.last35DaysCostUSD, unit: "USD", subtitle: "Not vendor billing")]
            } ?? [],
            balances: [
                QuotaBalance(label: "Total available", amount: balance.totalBalance, unit: currency, subtitle: "Official API"),
                QuotaBalance(label: "Prepaid remaining", amount: balance.toppedUpBalance, unit: currency, subtitle: "Official API"),
                QuotaBalance(label: "Granted", amount: balance.grantedBalance, unit: currency, subtitle: "Official API")
            ] + (totalTopUp.map {
                [QuotaBalance(label: "Total topped up", amount: $0, unit: currency, subtitle: "Manual anchor")]
            } ?? []),
            events: taskWraith?.events ?? [],
            analyticsBuckets: taskWraith?.analyticsBuckets ?? [],
            fetchState: .success
        )
    }
}

struct CerebrasCSVUsageSummary {
    let cost: Double
    let currency: String
    let periodStart: Date?
    let periodEnd: Date?
    let analyticsBuckets: [UsageAnalyticsBucket]
}

enum CerebrasCSVUsageParser {
    private struct DailyKey: Hashable {
        let date: Date
        let model: String
    }

    private struct DailyValue {
        var input = 0.0
        var output = 0.0
        var requests = 0.0
        var cost = 0.0
    }

    static func parse(data: Data, now: Date = Date()) -> CerebrasCSVUsageSummary? {
        guard let text = String(data: data, encoding: .utf8) else { return nil }
        let rows = CSVReader.rows(from: text)
        guard let header = rows.first, rows.count > 1 else { return nil }
        let names = header.map { normalizedHeader($0) }
        guard let costIndex = firstIndex(in: names, candidates: ["cost", "totalcost", "spend", "amount", "costusd"]) else {
            return nil
        }
        let dateIndex = firstIndex(
            in: names,
            candidates: [
                "date", "dateutc", "day", "time", "datetime", "datetimeutc",
                "timestamp", "timestamputc", "startdate", "startdateutc",
                "periodstart", "periodstartutc"
            ]
        )
        let modelIndex = firstIndex(in: names, candidates: ["model", "modelname", "modelid"])
        let inputIndex = firstIndex(in: names, candidates: ["inputtokens", "prompttokens"])
        let outputIndex = firstIndex(in: names, candidates: ["outputtokens", "completiontokens"])
        let requestIndex = firstIndex(in: names, candidates: ["requests", "requestcount", "calls"])
        let currencyIndex = firstIndex(in: names, candidates: ["currency"])
        var daily: [DailyKey: DailyValue] = [:]
        var total = 0.0
        var dates: [Date] = []
        var currency = "USD"

        for row in rows.dropFirst() where costIndex < row.count {
            let firstCell = row.isEmpty ? "" : normalizedHeader(row[0])
            let modelCell = modelIndex.flatMap { $0 < row.count ? normalizedHeader(row[$0]) : nil } ?? ""
            if ["total", "grandtotal", "summary"].contains(firstCell)
                || ["total", "grandtotal", "summary"].contains(modelCell) {
                continue
            }
            guard let cost = money(row[costIndex]), cost >= 0 else { continue }
            let date: Date
            if let dateIndex {
                guard dateIndex < row.count,
                      let parsed = ProviderDateParser.parse(row[dateIndex]) else { continue }
                date = parsed
            } else {
                date = utcCalendar.startOfDay(for: now)
            }
            let model = modelIndex.flatMap { $0 < row.count ? row[$0].trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty : nil }
                ?? "Cerebras"
            let key = DailyKey(date: utcCalendar.startOfDay(for: date), model: model)
            var value = daily[key] ?? DailyValue()
            value.cost += cost
            value.input += inputIndex.flatMap { $0 < row.count ? number(row[$0]) : nil } ?? 0
            value.output += outputIndex.flatMap { $0 < row.count ? number(row[$0]) : nil } ?? 0
            value.requests += requestIndex.flatMap { $0 < row.count ? number(row[$0]) : nil } ?? 0
            daily[key] = value
            total += cost
            if dateIndex != nil { dates.append(date) }
            if let currencyIndex, currencyIndex < row.count {
                currency = normalizedCurrency(row[currencyIndex])
            }
        }

        guard !daily.isEmpty else { return nil }
        let buckets = daily.map { key, value in
            UsageAnalyticsBucket(
                startDate: key.date,
                endDate: utcCalendar.date(byAdding: .day, value: 1, to: key.date)
                    ?? key.date.addingTimeInterval(86_400),
                model: key.model,
                inputTokens: value.input,
                outputTokens: value.output,
                requests: value.requests,
                costUSD: currency == "USD" ? value.cost : nil,
                source: .officialAPI,
                note: currency == "USD" ? "Cerebras Analytics CSV" : "Cerebras Analytics CSV - \(currency) \(value.cost)"
            )
        }.sorted { $0.startDate > $1.startDate }
        return CerebrasCSVUsageSummary(
            cost: total,
            currency: currency,
            periodStart: dates.min(),
            periodEnd: dates.max(),
            analyticsBuckets: buckets
        )
    }

    private static func normalizedHeader(_ value: String) -> String {
        value.lowercased().filter(\.isLetter)
    }

    private static func firstIndex(in names: [String], candidates: [String]) -> Int? {
        candidates.compactMap { names.firstIndex(of: $0) }.first
    }

    private static func money(_ value: String) -> Double? {
        number(value.replacingOccurrences(of: "$", with: "").replacingOccurrences(of: "GBP", with: "", options: .caseInsensitive).replacingOccurrences(of: "EUR", with: "", options: .caseInsensitive))
    }

    private static func number(_ value: String) -> Double? {
        Double(value.replacingOccurrences(of: ",", with: "").trimmingCharacters(in: .whitespacesAndNewlines))
    }

    private static var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return calendar
    }
}

private enum CSVReader {
    static func rows(from text: String) -> [[String]] {
        var rows: [[String]] = []
        var row: [String] = []
        var field = ""
        var quoted = false
        var index = text.startIndex

        while index < text.endIndex {
            let character = text[index]
            if quoted {
                if character == "\"" {
                    let next = text.index(after: index)
                    if next < text.endIndex, text[next] == "\"" {
                        field.append("\"")
                        index = next
                    } else {
                        quoted = false
                    }
                } else {
                    field.append(character)
                }
            } else {
                switch character {
                case "\"": quoted = true
                case ",":
                    row.append(field)
                    field = ""
                case "\n":
                    row.append(field.trimmingCharacters(in: .newlines))
                    if !row.allSatisfy({ $0.isEmpty }) { rows.append(row) }
                    row = []
                    field = ""
                case "\r": break
                default: field.append(character)
                }
            }
            index = text.index(after: index)
        }
        row.append(field)
        if !row.allSatisfy({ $0.isEmpty }) { rows.append(row) }
        return rows
    }
}

private func cachedCerebrasWebBillingReading(from fields: [String: String]) -> WebBillingReading? {
    let balance = nonnegativeDouble(fields[SpendProviderCredentialField.cerebrasCachedBalance])
    let spend = nonnegativeDouble(fields[SpendProviderCredentialField.cerebrasCachedSpend])
    guard balance != nil || spend != nil else { return nil }

    return WebBillingReading(
        balance: balance,
        spend: spend,
        currency: normalizedCurrency(fields[SpendProviderCredentialField.cerebrasCachedCurrency]),
        periodEnd: ProviderDateParser.parse(fields[SpendProviderCredentialField.cerebrasCachedResetAt])
    )
}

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
