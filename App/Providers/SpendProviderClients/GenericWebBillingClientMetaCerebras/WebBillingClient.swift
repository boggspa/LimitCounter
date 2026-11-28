import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - WebBillingClient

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

