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
public nonisolated struct WebBillingReading: Sendable, Codable {
    public let balance: Double?
    public let spend: Double?
    public let currency: String
    public let periodEnd: Date?

    public init(
        balance: Double?,
        spend: Double?,
        currency: String,
        periodEnd: Date?
     ) {
        self.balance = balance
        self.spend = spend
        self.currency = currency
        self.periodEnd = periodEnd
     }

    public var isEmpty: Bool {
        balance == nil && spend == nil
    }
}

/// Meta's browser billing surface is not a public API and applies aggressive
/// anti-abuse controls. Keep dashboard refreshes from repeatedly navigating an
/// authenticated browser-equivalent request while retaining the last reading.
enum MetaWebBillingRefreshCadence {
    static let successfulFetchInterval: TimeInterval = 60 * 60
    static let failedFetchRetryInterval: TimeInterval = 6 * 60 * 60

    static func isDue(
        now: Date,
        lastSuccessfulFetchAt: Date?,
        lastAttemptAt: Date?
    ) -> Bool {
        guard let lastAttemptAt else { return true }

        if let lastSuccessfulFetchAt, lastSuccessfulFetchAt >= lastAttemptAt {
            return now.timeIntervalSince(lastSuccessfulFetchAt) >= successfulFetchInterval
        }

        return now.timeIntervalSince(lastAttemptAt) >= failedFetchRetryInterval
    }
}

actor MetaWebBillingRefreshCache {
    enum FetchDecision {
        case fetch
        case cached(WebBillingReading?)
    }

    private struct PersistedReading: Codable {
        let balance: Double?
        let spend: Double?
        let currency: String
        let periodEnd: Date?

        init(_ reading: WebBillingReading) {
            balance = reading.balance
            spend = reading.spend
            currency = reading.currency
            periodEnd = reading.periodEnd
        }

        var webBillingReading: WebBillingReading {
            WebBillingReading(
                balance: balance,
                spend: spend,
                currency: currency,
                periodEnd: periodEnd
            )
        }
    }

    private struct PersistedState: Codable {
        let sessionFingerprint: String
        var reading: PersistedReading?
        var lastSuccessfulFetchAt: Date?
        var lastAttemptAt: Date?
    }

    static let shared = MetaWebBillingRefreshCache()

    private static let appGroupID = "group.com.chrisizatt.LLMUsageCounter"
    private static let defaultPersistenceKey = "meta.webBillingRefreshCache.v1"

    private let defaults: UserDefaults
    private let persistenceKey: String
    private var state: PersistedState?

    init(
        defaults: UserDefaults? = nil,
        persistenceKey: String = MetaWebBillingRefreshCache.defaultPersistenceKey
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
        return .cached(state.reading?.webBillingReading)
    }

    @discardableResult
    func recordResult(
        _ reading: WebBillingReading?,
        for cookieHeader: String,
        now: Date
    ) -> WebBillingReading? {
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
            next.reading = PersistedReading(reading)
            next.lastSuccessfulFetchAt = now
        }
        state = next
        persist()

        return reading ?? next.reading?.webBillingReading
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

/// Scrapes a provider billing page with an imported cookie header and extracts
/// the current balance / billing-period spend. Mirrors the Ollama/Mistral
/// web-session pattern: the user signs in inside the embedded browser, the
/// normalized cookie header is stored in Keychain, and this client re-reads the
/// page on each refresh.
public struct WebBillingClient: Sendable {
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
    ) async -> WebBillingReading? {
        guard !cookieHeader.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
            return nil
         }

        var request = URLRequest(url: baseURL, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        request.setValue(
             "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Safari/537.36",
            forHTTPHeaderField: "User-Agent"
         )
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")

         // Cookie-inert session: billing pages rotate session cookies via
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
                print("[WebBillingClient] Rotated cookies were received but could not be persisted")
                return nil
            }
        }

        return Self.parse(html: html, now: now)
     }

     // MARK: Parsing

     /// Parses a billing page into a balance reading. The parser is
      /// provider-agnostic: it scans the rendered text and any embedded
      /// script/RSC payload for currency amounts near balance/spend labels,
      /// so it survives React comment splitting, tag splitting, and
      /// flight-payload-only pages the same way the Mistral parser does.
    public static func parse(html: String, now: Date) -> WebBillingReading? {
        let renderedText = MistralWebSubscriptionClient.normalizedRenderedText(from: html)
        let payloadText = MistralWebSubscriptionClient.normalizedScriptPayloadText(from: html)

         // A signed-out page renders a login form and no balance.
        if renderedText.range(of: "Sign in", options: .caseInsensitive) != nil
            || renderedText.range(of: "Log in", options: .caseInsensitive) != nil {
            if renderedText.range(of: "balance", options: .caseInsensitive) == nil
                 && renderedText.range(of: "spend", options: .caseInsensitive) == nil {
                return nil
             }
         }

        let balance = balanceReading(in: renderedText, now: now)
             ?? balanceReading(in: payloadText, now: now)
        let spend = spendReading(in: renderedText, now: now)
             ?? spendReading(in: payloadText, now: now)
        let periodEnd = balance?.periodEnd ?? spend?.periodEnd
        let currency = balance?.currency ?? spend?.currency ?? MistralWebSubscriptionClient.fallbackCurrency(in: renderedText)

        guard balance != nil || spend != nil else { return nil }

        return WebBillingReading(
            balance: balance?.amount,
            spend: spend?.amount,
            currency: currency,
            periodEnd: periodEnd
         )
     }

     /// A labeled currency amount. `labels` are the phrases that introduce the
      /// value (e.g. "current balance", "available credit"). The first currency
      /// amount after a label wins; a second amount in the same block is the
      /// allowance/limit.
    private struct LabeledAmount {
        let amount: Double
        let allowance: Double?
        let currency: String?
        let periodEnd: Date?
     }

    private static func balanceReading(in text: String, now: Date) -> LabeledAmount? {
        labeledAmount(
            labels: ["current balance", "available balance", "available credit", "balance", "credit balance", "remaining balance"],
            in: text,
            now: now
         )
     }

    private static func spendReading(in text: String, now: Date) -> LabeledAmount? {
        labeledAmount(
            labels: ["spend this billing period", "spend to date", "billing period spend", "spend", "total spend", "used this period"],
            in: text,
            now: now
         )
     }

    private static func labeledAmount(labels: [String], in text: String, now: Date) -> LabeledAmount? {
        guard !text.isEmpty else { return nil }
        for label in labels {
            if let reading = firstLabeledAmount(label: label, in: text, now: now) {
                return reading
             }
         }
        return nil
     }

    private static func firstLabeledAmount(label: String, in text: String, now: Date) -> LabeledAmount? {
        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let labelRange = text.range(of: label, options: .caseInsensitive, range: searchStart..<text.endIndex) {
            let blockStart = labelRange.upperBound
            var blockEnd = text.index(blockStart, offsetBy: 400, limitedBy: text.endIndex) ?? text.endIndex
            for stop in ["current balance", "available balance", "available credit", "spend this billing period", "spend to date", "billing period spend", "total spend"] where stop != label {
                if let stopRange = text.range(of: stop, options: .caseInsensitive, range: blockStart..<blockEnd) {
                    blockEnd = stopRange.lowerBound
                 }
             }
            let block = String(text[blockStart..<blockEnd])
            let amounts = MistralWebSubscriptionClient.extractCurrencyAmounts(from: block)
            if let amount = amounts.first {
                return LabeledAmount(
                    amount: amount,
                    allowance: amounts.count >= 2 ? amounts[1] : nil,
                    currency: MistralWebSubscriptionClient.detectedCurrency(in: block),
                    periodEnd: MistralWebSubscriptionClient.extractResetDate(from: block, now: now)
                  )
             }
            searchStart = labelRange.upperBound
         }
        return nil
     }
}

/// The last subscription-page reading of each Mistral account: parsed numbers
/// only, never cookies or page HTML. When the page cannot be read — the
/// session ended, the network failed — the account shows this reading, marked
/// stale, instead of dropping its API meter or borrowing another account's.
enum MistralWebReadingCache {
    struct Entry: Codable, Equatable {
        let reading: MistralWebSubscriptionResult
        let fetchedAt: Date
    }

    private static let appGroupID = "group.com.chrisizatt.LLMUsageCounter"

    static func key(for account: ProviderAccountKey) -> String {
        "mistral.webReading.v1.\(account.rawValue)"
    }

    static func load(for account: ProviderAccountKey, defaults: UserDefaults? = nil) -> Entry? {
        let defaults = defaults ?? UserDefaults(suiteName: appGroupID) ?? .standard
        guard let data = defaults.data(forKey: key(for: account)) else { return nil }
        return try? JSONDecoder().decode(Entry.self, from: data)
    }

    static func save(
        _ reading: MistralWebSubscriptionResult,
        fetchedAt: Date,
        for account: ProviderAccountKey,
        defaults: UserDefaults? = nil
    ) {
        let defaults = defaults ?? UserDefaults(suiteName: appGroupID) ?? .standard
        guard let data = try? JSONEncoder().encode(Entry(reading: reading, fetchedAt: fetchedAt)) else { return }
        defaults.set(data, forKey: key(for: account))
    }

    static func clear(for account: ProviderAccountKey, defaults: UserDefaults? = nil) {
        let defaults = defaults ?? UserDefaults(suiteName: appGroupID) ?? .standard
        defaults.removeObject(forKey: key(for: account))
    }
}

public struct MistralProviderClient: AccountScopedProviderClient {
    public let providerID: ProviderID = .mistral

    private let webClient: MistralWebSubscriptionClient
    private let readingDefaults: UserDefaults?

    public init() {
        self.init(webClient: MistralWebSubscriptionClient(), readingDefaults: nil)
    }

    /// `readingDefaults` holds the last web readings and the anchor
    /// watermarks; `nil` is the app group.
    init(webClient: MistralWebSubscriptionClient, readingDefaults: UserDefaults?) {
        self.webClient = webClient
        self.readingDefaults = readingDefaults
    }

    struct MeterAssembly {
        let windows: [QuotaWindow]
        let signals: [QuotaSignal]
        let planName: String?
    }

    /// The web reading an account's meters use, and what the card says about
    /// it. A reading from this fetch is used as it is. Otherwise the account's
    /// last reading stands in — a stale tombstone — until its billing period
    /// resets, with a signal naming when it was taken and, when the session
    /// ended, that only a fresh import of this account brings it back.
    struct WebReadingResolution {
        let reading: MistralWebSubscriptionResult?
        /// When `reading` came from the cache, the moment it was taken.
        let staleSince: Date?
        let signals: [QuotaSignal]
        let signedOut: Bool
    }

    /// A transient miss is not worth a signal until the reading standing in
    /// for it is this old; the card's age stamp already shows it.
    static let staleReadingSignalAge: TimeInterval = 60 * 60

    static func resolveWebReading(
        outcome: MistralWebSubscriptionOutcome?,
        cached: MistralWebReadingCache.Entry?,
        now: Date
    ) -> WebReadingResolution {
        guard let outcome else {
            return WebReadingResolution(reading: nil, staleSince: nil, signals: [], signedOut: false)
        }
        if let reading = outcome.reading {
            return WebReadingResolution(reading: reading, staleSince: nil, signals: [], signedOut: false)
        }

        let standIn = cached.flatMap { isCurrent($0, now: now) ? $0 : nil }
        let takenAt = standIn.map { " These meters are the reading from \(readingStamp($0.fetchedAt))." } ?? ""
        var signals: [QuotaSignal] = []
        switch outcome {
        case .signedOut:
            signals.append(
                QuotaSignal(
                    kind: .scheduledReset,
                    title: "Mistral sign-in expired",
                    message: "admin.mistral.ai signed this account out, so its meters cannot refresh.\(takenAt) Import this account's session again in Settings to reconnect it.",
                    severity: .warning,
                    confidence: 1,
                    detectedAt: now
                )
            )
        case .unreadable(let reason):
            if let standIn, now.timeIntervalSince(standIn.fetchedAt) >= staleReadingSignalAge {
                signals.append(
                    QuotaSignal(
                        kind: .scheduledReset,
                        title: "Mistral reading is stale",
                        message: "The subscription page could not be read: \(reason).\(takenAt)",
                        severity: .info,
                        confidence: 1,
                        detectedAt: now
                    )
                )
            }
        case .reading:
            break
        }
        return WebReadingResolution(
            reading: standIn?.reading,
            staleSince: standIn?.fetchedAt,
            signals: signals,
            signedOut: outcome == .signedOut
        )
    }

    /// A reading describes one billing period; once that period resets, its
    /// numbers belong to a month that is over. Without a reset date it is
    /// trusted for the calendar month (UTC) it was taken in.
    static func isCurrent(_ entry: MistralWebReadingCache.Entry, now: Date) -> Bool {
        if let periodEnd = entry.reading.periodEnd {
            return periodEnd > now
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return calendar.isDate(entry.fetchedAt, equalTo: now, toGranularity: .month)
    }

    /// Absolute, so the message — and the CloudKit status hash built from it —
    /// stays the same on every fetch that falls back to the same reading.
    private static func readingStamp(_ date: Date) -> String {
        date.formatted(.dateTime.day().month(.abbreviated).hour().minute())
    }

    /// Builds the API and Vibe meters, choosing the best source per meter:
    /// web subscription page, then Admin API split, then the manual anchor or
    /// local estimate. Each meter falls back independently so a partial web
    /// parse (one meter missing) cannot suppress the other meter's fallback.
    static func assembleMeters(
        webResult: MistralWebSubscriptionResult?,
        admin: MistralAdminUsageResult?,
        local: MistralLocalUsageSummary?,
        fields: [String: String],
        fallbackManualAllowance: Double? = nil,
        budgetUSD: Double? = nil,
        now: Date,
        account: ProviderAccountKey = .primary(.mistral),
        staleWebReadingNote: String? = nil,
        watermarkDefaults: UserDefaults? = nil
    ) -> MeterAssembly {
        let rawManualVibeAllowance = positiveDouble(fields[SpendProviderCredentialField.manualAllowance])
            ?? fallbackManualAllowance
        let rawManualVibeSpend = nonnegativeDouble(fields[SpendProviderCredentialField.manualSpent])
        let rawManualApiSpend = nonnegativeDouble(fields[SpendProviderCredentialField.mistralApiSpent])
        let rawManualApiAllowance = positiveDouble(fields[SpendProviderCredentialField.mistralApiAllowance])
        let manualCurrency = normalizedCurrency(fields[SpendProviderCredentialField.manualCurrency])
        let manualReset = ProviderDateParser.parse(fields[SpendProviderCredentialField.manualResetAt])
        let planName = fields[SpendProviderCredentialField.manualPlanName]

        let manualVibeAllowance = MistralVibeBudgetResolver.effectiveAllowance(
            rawAllowance: rawManualVibeAllowance,
            currency: manualCurrency,
            planName: planName,
            configuredBudgetUSD: budgetUSD
        )
        let manualApiAllowance = MistralVibeBudgetResolver.defaultApiAllowance(
            rawAllowance: rawManualApiAllowance,
            currency: manualCurrency,
            planName: planName
        )
        let discardedLegacyAnchor = MistralVibeBudgetResolver.shouldDiscardLegacyAnchor(
            rawAllowance: rawManualVibeAllowance,
            rawSpent: rawManualVibeSpend,
            currency: manualCurrency,
            planName: planName
        )
        let manualVibeSpend = discardedLegacyAnchor ? nil : rawManualVibeSpend

        var windows: [QuotaWindow] = []
        var signals: [QuotaSignal] = []

        // The Admin API only splits into two meters when it itemizes Vibe
        // spend. Its opaque-but-complete total still beats manual estimates,
        // but only when no web reading exists at all.
        let useAdminCombinedTotal = webResult == nil
            && admin?.vibeSpend == nil
            && admin?.totalSpendIsComplete == true

        if useAdminCombinedTotal, let admin {
            let adminVibeAllowance = manualVibeAllowance.flatMap {
                MistralVibeBudgetResolver.convert($0, from: manualCurrency, to: admin.currency)
            } ?? (admin.currency == "USD" ? budgetUSD : nil)
            windows.append(
                QuotaWindow(
                    label: "Mistral usage this billing period",
                    windowKind: .monthly,
                    used: admin.totalSpend,
                    total: adminVibeAllowance,
                    resetDate: admin.periodEnd ?? manualReset,
                    unit: admin.currency,
                    subtitle: "Official Mistral Admin API total"
                )
            )
            return MeterAssembly(windows: windows, signals: signals, planName: planName)
        }

        // API meter: web page, then Admin API split, then manual anchor.
        if let webResult, let apiSpent = webResult.apiSpent {
            let apiAllowance = webResult.apiAllowance
                ?? manualApiAllowance
                ?? MistralVibeBudgetResolver.defaultApiAllowance(rawAllowance: nil, currency: webResult.currency, planName: webResult.planName ?? planName)
            windows.append(
                QuotaWindow(
                    label: "API usage",
                    windowKind: .monthly,
                    used: apiSpent,
                    total: apiAllowance,
                    resetDate: webResult.periodEnd ?? manualReset,
                    unit: webResult.currency,
                    subtitle: staleWebReadingNote ?? "Available via the API and Studio"
                )
            )
        } else if let admin, let vibeSpend = admin.vibeSpend {
            let adminApiAllowance = manualApiAllowance.flatMap {
                MistralVibeBudgetResolver.convert($0, from: manualCurrency, to: admin.currency)
            } ?? MistralVibeBudgetResolver.defaultApiAllowance(rawAllowance: nil, currency: admin.currency, planName: planName)
            windows.append(
                QuotaWindow(
                    label: "API usage",
                    windowKind: .monthly,
                    used: max(0, admin.totalSpend - vibeSpend),
                    total: adminApiAllowance,
                    resetDate: admin.periodEnd ?? manualReset,
                    unit: admin.currency,
                    subtitle: "Available via the API and Studio"
                )
            )
        } else if let apiSpend = rawManualApiSpend {
            windows.append(
                QuotaWindow(
                    label: "API usage",
                    windowKind: .monthly,
                    used: apiSpend,
                    total: manualApiAllowance,
                    resetDate: manualReset,
                    unit: manualCurrency,
                    subtitle: "Available via the API and Studio"
                )
            )
        }

        // Vibe meter: web page, then Admin API split, then the manual anchor
        // advanced by the local watermark, then the pure local estimate.
        if let webResult, let vibeSpent = webResult.vibeSpent {
            let vibeAllowance = webResult.vibeAllowance
                ?? manualVibeAllowance
                ?? MistralVibeBudgetResolver.effectiveAllowance(rawAllowance: nil, currency: webResult.currency, planName: webResult.planName ?? planName, configuredBudgetUSD: budgetUSD)
            windows.append(
                QuotaWindow(
                    label: "Vibe Code usage",
                    windowKind: .monthly,
                    used: vibeSpent,
                    total: vibeAllowance,
                    resetDate: webResult.periodEnd ?? manualReset,
                    unit: webResult.currency,
                    subtitle: staleWebReadingNote ?? "Vibe Code includes extra monthly usage"
                )
            )
        } else if let admin, let vibeSpend = admin.vibeSpend {
            let adminVibeAllowance = manualVibeAllowance.flatMap {
                MistralVibeBudgetResolver.convert($0, from: manualCurrency, to: admin.currency)
            } ?? (admin.currency == "USD" ? budgetUSD : nil)
            windows.append(
                QuotaWindow(
                    label: "Vibe Code usage",
                    windowKind: .monthly,
                    used: vibeSpend,
                    total: adminVibeAllowance,
                    resetDate: admin.periodEnd ?? manualReset,
                    unit: admin.currency,
                    subtitle: "Vibe Code includes extra monthly usage"
                )
            )
        } else if let manualSpend = manualVibeSpend {
            if let manualReset, manualReset <= now {
                signals.append(
                    QuotaSignal(
                        kind: .scheduledReset,
                        title: "Billing anchor expired",
                        message: "Update the Mistral Vibe Code reading for the new billing cycle.",
                        severity: .info,
                        confidence: 1,
                        windowLabel: "Vibe Code usage",
                        detectedAt: now
                    )
                )
            } else {
                let baseSignature = fields[SpendProviderCredentialField.anchorUpdatedAt]
                    ?? "\(manualSpend)|\(rawManualVibeAllowance ?? 0)|\(manualReset?.timeIntervalSince1970 ?? 0)"
                // Doctrine version forces a watermark rebase when local cost math changes.
                let signature = "\(MistralVibeUsageReader.estimateDoctrineVersion)|\(baseSignature)"
                let anchorUpdatedAt = ProviderDateParser.parse(
                    fields[SpendProviderCredentialField.anchorUpdatedAt]
                )
                let adjustment = MistralAnchorWatermarkStore.adjustment(
                    anchoredSpend: manualSpend,
                    currentLocalSpendUSD: local?.currentMonthCostUSD,
                    currency: manualCurrency,
                    signature: signature,
                    initialLocalIncrementUSD: anchorUpdatedAt.map {
                        local?.costUSD(since: $0) ?? 0
                    } ?? 0,
                    now: now,
                    account: account,
                    defaults: watermarkDefaults
                )
                windows.append(
                    QuotaWindow(
                        label: "Vibe Code usage",
                        windowKind: .monthly,
                        used: adjustment.spend,
                        total: manualVibeAllowance,
                        resetDate: manualReset,
                        unit: manualCurrency,
                        subtitle: adjustment.localIncrement > 0
                            ? "Manual Vibe reading plus TaskWraith-style local estimate"
                            : "Vibe Code includes extra monthly usage"
                    )
                )
            }
        } else if let local {
            let localCurrency = manualCurrency
            let localSpend = MistralVibeBudgetResolver.amountInCurrency(
                local.currentMonthCostUSD,
                currency: localCurrency
            ) ?? local.currentMonthCostUSD
            windows.append(
                QuotaWindow(
                    label: "Vibe Code usage",
                    windowKind: .monthly,
                    used: localSpend,
                    total: manualVibeAllowance,
                    resetDate: manualReset,
                    unit: localCurrency,
                    subtitle: discardedLegacyAnchor
                        ? "TaskWraith-style local estimate; legacy shared-pool anchor ignored"
                        : "TaskWraith-style local estimate"
                )
            )
        }

        return MeterAssembly(
            windows: windows,
            signals: signals,
            planName: webResult?.planName ?? planName
        )
    }

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        try await fetchSnapshot(credentials: credentials, account: .primary(.mistral), userInitiated: false)
    }

    public func fetchSnapshot(
        credentials: ProviderCredential?,
        account: ProviderAccountKey,
        userInitiated: Bool
    ) async throws -> QuotaSnapshot {
        let now = Date()
        // ~/.vibe records sessions but not the account that ran them, so it
        // belongs to the primary account; a second account reads a folder
        // only when it was given one of its own.
        #if os(macOS)
        let fallback: URL? = account.isPrimary
            ? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".vibe", isDirectory: true)
            : nil
        #else
        let fallback: URL? = nil
        #endif
        let access = SecurityScopedCredentialAccess.resolve(credentials: credentials, fallbackURL: fallback)
        defer { access?.stop() }
        let local = access.flatMap { MistralVibeUsageReader.read(rootURL: $0.url, now: now) }
        let fields = credentials?.extraFields ?? [:]
        let token = credentials?.normalizedAccessToken
        let admin: MistralAdminUsageResult? = if let token, !token.isEmpty {
            await MistralAdminUsageClient().fetch(apiKey: token, now: now)
        } else {
            nil
        }
        let webSessionCookie = fields["mistralCookieHeader"] ?? fields["mistralCookie"]
        let webOutcome: MistralWebSubscriptionOutcome? = if let webSessionCookie, !webSessionCookie.isEmpty {
            await webClient.fetch(
                cookieHeader: webSessionCookie,
                now: now,
                persistCookieHeader: {
                    await persistImportedCookieHeader(
                        $0,
                        account: account,
                        field: "mistralCookieHeader"
                    )
                }
            )
        } else {
            nil
        }

        switch webOutcome {
        case .reading(let reading):
            MistralWebReadingCache.save(reading, fetchedAt: now, for: account, defaults: readingDefaults)
            print("[MistralProvider] \(account.rawValue) web parse api=\(reading.apiSpent.map { String($0) } ?? "nil") vibe=\(reading.vibeSpent.map { String($0) } ?? "nil")")
        case .signedOut:
            print("[MistralProvider] \(account.rawValue) web session signed out")
        case .unreadable(let reason):
            print("[MistralProvider] \(account.rawValue) web page unreadable: \(reason)")
        case nil:
            break
        }
        let web = Self.resolveWebReading(
            outcome: webOutcome,
            cached: webOutcome?.reading == nil
                ? MistralWebReadingCache.load(for: account, defaults: readingDefaults)
                : nil,
            now: now
        )

        let assembly = Self.assembleMeters(
            webResult: web.reading,
            admin: admin,
            local: local,
            fields: fields,
            fallbackManualAllowance: positiveDouble(credentials?.normalizedAccountIdentifier),
            // The monthly budget is set once per provider, for the primary
            // account; it says nothing about another account's plan.
            budgetUSD: account.isPrimary
                ? ProviderMonthlyBudgetStore.nonisolatedBudgetUSD(for: .mistral)
                : nil,
            now: now,
            account: account,
            staleWebReadingNote: web.staleSince.map { "Last reading \(Self.readingStamp($0))" },
            watermarkDefaults: readingDefaults
        )
        let windows = assembly.windows
        let signals = web.signals + assembly.signals
        var stats: [QuotaStat] = []

        if let admin, let vibeSpend = admin.vibeSpend {
            stats.append(
                QuotaStat(
                    label: admin.totalSpendIsComplete ? "Vibe portion" : "Vibe usage",
                    value: vibeSpend,
                    unit: admin.currency,
                    subtitle: "Official Admin API"
                )
            )
        }

        if let local {
            stats.append(contentsOf: [
                QuotaStat(
                    label: "Local 30D cost",
                    value: local.last30DaysCostUSD,
                    unit: "USD",
                    subtitle: "TaskWraith-style chars÷4 × catalogue"
                ),
                QuotaStat(label: "Input tokens", value: local.inputTokens, unit: "tokens", subtitle: "Estimated"),
                QuotaStat(label: "Output tokens", value: local.outputTokens, unit: "tokens", subtitle: "Estimated")
            ])
        }

        guard !windows.isEmpty || local != nil else {
            // Nothing current to stand in: the coordinator keeps the last
            // snapshot on screen and files this against the account.
            if web.signedOut {
                throw ProviderFetchError.credentialExpired(
                    "admin.mistral.ai signed this account out. Import its session again in Settings."
                )
            }
            throw ProviderFetchError.notConfigured
        }
        return QuotaSnapshot(
            providerID: .mistral,
            displayName: ProviderID.mistral.snapshotDisplayName,
            planName: assembly.planName ?? (admin == nil ? "Vibe" : "Admin API"),
            windows: windows,
            stats: stats,
            signals: signals,
            events: local?.events ?? [],
            analyticsBuckets: local?.analyticsBuckets ?? [],
            fetchState: .success,
            // Meters standing in from an earlier reading are that old, and the
            // card's age stamp should say so.
            fetchedAt: web.staleSince ?? now
        )
    }
}

private struct DeepSeekBalanceResponse: Decodable {
    struct Balance: Decodable {
        let currency: String
        let totalBalance: Double
        let grantedBalance: Double
        let toppedUpBalance: Double

        enum CodingKeys: String, CodingKey {
            case currency
            case totalBalance = "total_balance"
            case grantedBalance = "granted_balance"
            case toppedUpBalance = "topped_up_balance"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            currency = try container.decode(String.self, forKey: .currency)
            totalBalance = try Self.decodeAmount(container, forKey: .totalBalance)
            grantedBalance = try Self.decodeAmount(container, forKey: .grantedBalance)
            toppedUpBalance = try Self.decodeAmount(container, forKey: .toppedUpBalance)
        }

        private static func decodeAmount(
            _ container: KeyedDecodingContainer<CodingKeys>,
            forKey key: CodingKeys
        ) throws -> Double {
            if try container.decodeNil(forKey: key) {
                return 0
            }
            if let value = try? container.decode(Double.self, forKey: key) {
                return value
            }
            if let value = try? container.decode(Int.self, forKey: key) {
                return Double(value)
            }
            if let value = try? container.decode(String.self, forKey: key),
               let parsed = Double(value.trimmingCharacters(in: .whitespacesAndNewlines)) {
                return parsed
            }
            if let value = try? container.decode(String.self, forKey: key),
               let parsed = Double(value.replacingOccurrences(of: ",", with: "")),
               parsed.isFinite {
                return parsed
            }
            throw DecodingError.typeMismatch(
                Double.self,
                .init(
                    codingPath: container.codingPath + [key],
                    debugDescription: "Expected numeric balance value for \(key.rawValue)"
                )
            )
        }
    }

    let isAvailable: Bool
    let balanceInfos: [Balance]

    enum CodingKeys: String, CodingKey {
        case isAvailable = "is_available"
        case balanceInfos = "balance_infos"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        isAvailable = try container.decodeIfPresent(Bool.self, forKey: .isAvailable) ?? true
        balanceInfos = try container.decodeIfPresent([Balance].self, forKey: .balanceInfos) ?? []
    }
}

struct DeepSeekBalanceObservation: Equatable {
    let isAvailable: Bool
    let currency: String
    let totalBalance: Double
    let grantedBalance: Double
    let toppedUpBalance: Double
}

enum DeepSeekBalanceParser {
    static func parse(data: Data) -> DeepSeekBalanceObservation? {
        guard let decoded = try? JSONDecoder().decode(DeepSeekBalanceResponse.self, from: data),
              let selected = decoded.balanceInfos.first(where: { $0.currency.uppercased() == "USD" })
                ?? decoded.balanceInfos.first else {
            return nil
        }
        return DeepSeekBalanceObservation(
            isAvailable: decoded.isAvailable,
            currency: selected.currency.uppercased(),
            totalBalance: selected.totalBalance,
            grantedBalance: selected.grantedBalance,
            toppedUpBalance: selected.toppedUpBalance
        )
    }
}

enum DeepSeekTopUpMeter {
    static func creditUsed(totalTopUp: Double?, currentBalance: Double) -> Double? {
        guard let totalTopUp, totalTopUp > 0 else { return nil }
        return min(max(totalTopUp - currentBalance, 0), totalTopUp)
    }
}

struct DeepSeekObservedSpendState: Codable, Equatable {
    var currency: String
    var monthKey: String
    var lastBalance: Double
    var observedSpend: Double
}

enum DeepSeekObservedSpendAccumulator {
    static func updated(
        previous: DeepSeekObservedSpendState?,
        balance: Double,
        currency: String,
        monthKey: String
    ) -> DeepSeekObservedSpendState {
        guard var state = previous,
              state.currency == currency,
              state.monthKey == monthKey else {
            return DeepSeekObservedSpendState(
                currency: currency,
                monthKey: monthKey,
                lastBalance: balance,
                observedSpend: 0
            )
        }
        if balance < state.lastBalance {
            state.observedSpend += state.lastBalance - balance
        }
        state.lastBalance = balance
        return state
    }
}

private enum DeepSeekObservedSpendStore {
    private static let appGroupID = "group.com.chrisizatt.LLMUsageCounter"
    private static let stateKey = "deepseek.observedSpend.state"

    static func record(balance: Double, currency: String, now: Date = Date()) -> Double {
        let defaults = UserDefaults(suiteName: appGroupID) ?? .standard
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        let currentMonth = monthKey(for: now)
        let previous = defaults.data(forKey: stateKey).flatMap {
            try? decoder.decode(DeepSeekObservedSpendState.self, from: $0)
        }
        let state = DeepSeekObservedSpendAccumulator.updated(
            previous: previous,
            balance: balance,
            currency: currency,
            monthKey: currentMonth
        )
        if let data = try? encoder.encode(state) { defaults.set(data, forKey: stateKey) }
        return state.observedSpend
    }

    private static func monthKey(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM"
        return formatter.string(from: date)
    }
}

struct TaskWraithSpendSummary {
    let currentMonthCostUSD: Double
    let last35DaysCostUSD: Double
    let events: [UsageEvent]
    let analyticsBuckets: [UsageAnalyticsBucket]
}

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

