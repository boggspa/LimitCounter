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
// MARK: - WebBillingReading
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
