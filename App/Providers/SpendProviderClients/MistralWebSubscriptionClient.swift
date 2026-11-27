import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif

// MARK: - Mistral Web Subscription Client

public nonisolated struct MistralWebSubscriptionResult: Sendable, Codable, Equatable {
    public let planName: String?
    public let apiSpent: Double?
    public let apiAllowance: Double?
    public let vibeSpent: Double?
    public let vibeAllowance: Double?
    public let currency: String
    public let periodEnd: Date?

    public init(
        planName: String?,
        apiSpent: Double?,
        apiAllowance: Double?,
        vibeSpent: Double?,
        vibeAllowance: Double?,
        currency: String,
        periodEnd: Date?
    ) {
        self.planName = planName
        self.apiSpent = apiSpent
        self.apiAllowance = apiAllowance
        self.vibeSpent = vibeSpent
        self.vibeAllowance = vibeAllowance
        self.currency = currency
        self.periodEnd = periodEnd
    }
}

nonisolated enum ImportedCookieHeaderMerger {
    static func mergedHeader(
        existingHeader: String,
        response: HTTPURLResponse,
        requestURL: URL,
        allowedDomains: [String],
        now: Date = Date()
    ) -> String? {
        let fields = response.allHeaderFields.reduce(into: [String: String]()) { result, entry in
            result[String(describing: entry.key)] = entry.value as? String
                ?? String(describing: entry.value)
        }
        return mergedHeader(
            existingHeader: existingHeader,
            responseHeaderFields: fields,
            requestURL: requestURL,
            allowedDomains: allowedDomains,
            now: now
        )
    }

    static func mergedHeader(
        existingHeader: String,
        responseHeaderFields: [String: String],
        requestURL: URL,
        allowedDomains: [String],
        now: Date = Date()
    ) -> String? {
        guard let setCookie = responseHeaderFields.first(where: {
            $0.key.caseInsensitiveCompare("Set-Cookie") == .orderedSame
        })?.value else {
            return nil
        }

        let cookies = HTTPCookie.cookies(
            withResponseHeaderFields: ["Set-Cookie": setCookie],
            for: requestURL
        )
        guard !cookies.isEmpty else { return nil }

        var order: [String] = []
        var values: [String: String] = [:]
        for component in existingHeader.split(separator: ";", omittingEmptySubsequences: true) {
            let pair = component.split(separator: "=", maxSplits: 1, omittingEmptySubsequences: false)
            guard let rawName = pair.first else { continue }
            let name = rawName.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !name.isEmpty else { continue }
            if values[name] == nil {
                order.append(name)
            }
            values[name] = pair.count == 2
                ? String(pair[1]).trimmingCharacters(in: .whitespacesAndNewlines)
                : ""
        }

        let host = requestURL.host?.lowercased() ?? ""
        let requestPath = requestURL.path.isEmpty ? "/" : requestURL.path
        var didApplyCookie = false

        for cookie in cookies {
            let cookieDomain = cookie.domain
                .trimmingCharacters(in: CharacterSet(charactersIn: "."))
                .lowercased()
            guard domain(host, matches: cookieDomain),
                  allowedDomains.isEmpty || allowedDomains.contains(where: {
                      domain(cookieDomain, matches: $0.lowercased())
                          || domain(host, matches: $0.lowercased())
                  }),
                  path(requestPath, matches: cookie.path) else {
                continue
            }

            didApplyCookie = true
            if let expiresDate = cookie.expiresDate, expiresDate <= now {
                values.removeValue(forKey: cookie.name)
                order.removeAll { $0 == cookie.name }
                continue
            }

            if values[cookie.name] == nil {
                order.append(cookie.name)
            }
            values[cookie.name] = cookie.value
        }

        guard didApplyCookie else { return nil }
        return order.compactMap { name in
            values[name].map { "\(name)=\($0)" }
        }.joined(separator: "; ")
    }

    private static func domain(_ host: String, matches allowedDomain: String) -> Bool {
        let normalizedHost = host.trimmingCharacters(in: CharacterSet(charactersIn: ".")).lowercased()
        let normalizedDomain = allowedDomain.trimmingCharacters(
            in: CharacterSet(charactersIn: ".")
        ).lowercased()
        return normalizedHost == normalizedDomain
            || normalizedHost.hasSuffix("." + normalizedDomain)
    }

    private static func path(_ requestPath: String, matches cookiePath: String) -> Bool {
        let normalizedCookiePath = cookiePath.isEmpty ? "/" : cookiePath
        guard normalizedCookiePath != "/" else { return true }
        guard requestPath.hasPrefix(normalizedCookiePath) else { return false }
        return requestPath.count == normalizedCookiePath.count
            || normalizedCookiePath.hasSuffix("/")
            || requestPath.dropFirst(normalizedCookiePath.count).first == "/"
    }
}

nonisolated func persistImportedCookieHeader(
    _ cookieHeader: String,
    providerID: ProviderID,
    field: String
) async -> Bool {
    await persistImportedCookieHeader(cookieHeader, account: .primary(providerID), field: field)
}

/// Saves a rotated session into the keychain item of the account that sent
/// it. Filed under the provider alone, a second account's rotation replaced
/// the first account's session with its own.
nonisolated func persistImportedCookieHeader(
    _ cookieHeader: String,
    account: ProviderAccountKey,
    field: String
) async -> Bool {
    await MainActor.run {
        let didPersist = KeychainService.shared.updateExtraFields(
            [field: cookieHeader],
            for: account
        )
        if !didPersist {
            print("[ImportedCookieHeader] Failed to persist rotated cookies for \(account.rawValue)")
        }
        return didPersist
    }
}

/// What one read of admin.mistral.ai/subscription found.
public nonisolated enum MistralWebSubscriptionOutcome: Sendable, Equatable {
    case reading(MistralWebSubscriptionResult)
    /// The page wanted a sign-in: the imported session ended or was revoked,
    /// and only a fresh import brings it back.
    case signedOut
    /// Anything else that left no reading — a network failure, an error
    /// status, a page the parser does not recognise, or rotated cookies the
    /// keychain would not take. Worth retrying; not the user's to fix.
    case unreadable(String)

    public var reading: MistralWebSubscriptionResult? {
        if case .reading(let reading) = self { return reading }
        return nil
    }
}

public struct MistralWebSubscriptionClient: Sendable {
    static let subscriptionURL = URL(string: "https://admin.mistral.ai/subscription")!

    private let makeSession: @Sendable () -> URLSession

    public init() {
        self.init(makeSession: { URLSession(configuration: Self.cookieInertConfiguration()) })
    }

    init(makeSession: @escaping @Sendable () -> URLSession) {
        self.makeSession = makeSession
    }

    /// admin.mistral.ai rotates session cookies via Set-Cookie, and a shared
    /// cookie jar would override the imported Keychain header on every fetch
    /// after the first.
    nonisolated static func cookieInertConfiguration() -> URLSessionConfiguration {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = 15
        return configuration
    }

    public func fetch(
        cookieHeader: String,
        now: Date,
        persistCookieHeader: ((String) async -> Bool)? = nil
    ) async -> MistralWebSubscriptionOutcome {
        let url = Self.subscriptionURL
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/125.0.0.0 Safari/537.36",
            forHTTPHeaderField: "User-Agent"
        )
        request.setValue("text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8", forHTTPHeaderField: "Accept")

        let session = makeSession()
        defer { session.finishTasksAndInvalidate() }

        let data: Data
        let httpResponse: HTTPURLResponse
        do {
            let (body, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse else {
                return .unreadable("admin.mistral.ai sent no HTTP response")
            }
            data = body
            httpResponse = response
        } catch {
            return .unreadable(error.localizedDescription)
        }

        if [401, 403].contains(httpResponse.statusCode) || Self.isSignInRedirect(httpResponse.url) {
            return .signedOut
        }
        guard (200...299).contains(httpResponse.statusCode) else {
            return .unreadable("admin.mistral.ai answered HTTP \(httpResponse.statusCode)")
        }
        guard let html = String(data: data, encoding: .utf8) else {
            return .unreadable("admin.mistral.ai sent a page that is not UTF-8 text")
        }
        if Self.isSignInPage(html: html) {
            return .signedOut
        }

        if let rotatedHeader = ImportedCookieHeaderMerger.mergedHeader(
            existingHeader: cookieHeader,
            response: httpResponse,
            requestURL: url,
            allowedDomains: ["mistral.ai"]
        ), rotatedHeader != cookieHeader {
            guard let persistCookieHeader,
                  await persistCookieHeader(rotatedHeader) else {
                print("[MistralWebSubscriptionClient] Rotated cookies were received but could not be persisted")
                return .unreadable("Mistral rotated this session, and the new cookies could not be saved to Keychain")
            }
        }

        guard let reading = Self.parse(html: html, now: now) else {
            return .unreadable("The subscription page had no usage meters Limit Counter recognises")
        }
        return .reading(reading)
    }

    // MARK: Parsing

    struct MeterReading {
        let spent: Double
        let allowance: Double?
        let resetDate: Date?
        let currency: String?
    }

    /// Landmarks that end a meter block. Only searched forward from a section
    /// occurrence, so the same words appearing elsewhere in the document
    /// (tooltips, navigation, RSC payload duplicates) cannot clip a block that
    /// has not started yet. Deliberately not plain "pay-as-you-go": that phrase
    /// shows up in tooltip copy inside the meter blocks themselves.
    private static let sectionStopLabels = [
        "api usage"
    ] + vibeMeterLabels.map { $0.lowercased() } + [
        "pay-as-you-go & spending limit",
        "estimated price",
        "estimated total",
        "current plan"
    ]

    /// Headings of the Vibe meter, newest first. Mistral renamed "Included
    /// Vibe Code usage" to "Vibe & Studio" in November 2026; the old heading
    /// stays so a page still serving it keeps parsing.
    static let vibeMeterLabels = [
        "Vibe & Studio usage",
        "Vibe & Studio",
        "Vibe and Studio",
        "Vibe Code usage"
    ]

    /// Normalized meter blocks are ~200 characters; the cap bounds the scan
    /// when no stop label follows an occurrence.
    private static let maximumBlockLength = 800

    /// Whether the request for the subscription page ended at Mistral's
    /// sign-in service (auth.mistral.ai, v2.auth.mistral.ai), where a lapsed
    /// session is sent. Any other host is a moved page, not a sign-out.
    static func isSignInRedirect(_ finalURL: URL?) -> Bool {
        guard let finalURL,
              let host = finalURL.host?.lowercased(),
              host != subscriptionURL.host?.lowercased() else {
            return false
        }
        let path = finalURL.path.lowercased()
        return host.hasPrefix("auth.") || host.contains(".auth.")
            || ["login", "signin", "sign-in"].contains { path.contains($0) }
    }

    /// Whether admin.mistral.ai answered with its sign-in form instead of the
    /// subscription page.
    static func isSignInPage(html: String) -> Bool {
        isSignInPage(renderedText: normalizedRenderedText(from: html))
    }

    private static func isSignInPage(renderedText: String) -> Bool {
        renderedText.range(of: "Sign in to your account", options: .caseInsensitive) != nil
    }

    public static func parse(html: String, now: Date) -> MistralWebSubscriptionResult? {
        let renderedText = normalizedRenderedText(from: html)
        if isSignInPage(renderedText: renderedText) {
            return nil
        }

        let payloadText = normalizedScriptPayloadText(from: html)

        let apiReading = meterReading(labeled: "API usage", in: renderedText, now: now)
            ?? meterReading(labeled: "API usage", in: payloadText, now: now)
        let vibeReading = vibeMeterReading(in: renderedText, now: now)
            ?? vibeMeterReading(in: payloadText, now: now)

        guard apiReading != nil || vibeReading != nil else { return nil }

        return MistralWebSubscriptionResult(
            planName: planName(in: renderedText) ?? planName(in: payloadText),
            apiSpent: apiReading?.spent,
            apiAllowance: apiReading?.allowance,
            vibeSpent: vibeReading?.spent,
            vibeAllowance: vibeReading?.allowance,
            currency: apiReading?.currency ?? vibeReading?.currency ?? fallbackCurrency(in: renderedText),
            periodEnd: vibeReading?.resetDate ?? apiReading?.resetDate
        )
    }

    /// Returns the first occurrence of `label` that is followed by at least one
    /// currency amount before the next section landmark. Iterating occurrences
    /// keeps duplicated strings in navigation or embedded payloads harmless.
    /// The Vibe meter under whichever heading the page uses. Every Vibe
    /// heading is exempt from ending the block, so a description that repeats
    /// the meter's name ("allowance for Vibe & Studio") cannot clip its amounts.
    static func vibeMeterReading(in text: String, now: Date) -> MeterReading? {
        let ownLabels = Set(vibeMeterLabels.map { $0.lowercased() })
        for label in vibeMeterLabels {
            if let reading = meterReading(labeled: label, in: text, now: now, ignoringStops: ownLabels) {
                return reading
            }
        }
        return nil
    }

    static func meterReading(
        labeled label: String,
        in text: String,
        now: Date,
        ignoringStops ignoredStops: Set<String> = []
    ) -> MeterReading? {
        guard !text.isEmpty else { return nil }
        let normalizedLabel = label.lowercased()
        var searchStart = text.startIndex
        while searchStart < text.endIndex,
              let labelRange = text.range(of: label, options: .caseInsensitive, range: searchStart..<text.endIndex) {
            let blockStart = labelRange.upperBound
            var blockEnd = text.index(blockStart, offsetBy: maximumBlockLength, limitedBy: text.endIndex) ?? text.endIndex
            for stop in sectionStopLabels where stop != normalizedLabel && !ignoredStops.contains(stop) {
                if let stopRange = text.range(of: stop, options: .caseInsensitive, range: blockStart..<blockEnd) {
                    blockEnd = stopRange.lowerBound
                }
            }
            let block = String(text[blockStart..<blockEnd])
            let amounts = extractCurrencyAmounts(from: block)
            if let spent = amounts.first {
                return MeterReading(
                    spent: spent,
                    allowance: amounts.count >= 2 ? amounts[1] : nil,
                    resetDate: extractResetDate(from: block, now: now),
                    currency: detectedCurrency(in: block)
                )
            }
            searchStart = labelRange.upperBound
        }
        return nil
    }

    // MARK: Text normalization

    /// Text the way a browser renders it: comments removed (React SSR inserts
    /// `<!-- -->` between text segments), scripts/styles dropped, tags
    /// collapsed to spaces (amounts can be split across inline elements),
    /// entities decoded, whitespace collapsed.
    static func normalizedRenderedText(from html: String) -> String {
        var text = replacingPattern(#"<!--[\s\S]*?-->"#, in: html, with: "")
        text = replacingPattern(#"<script\b[^>]*>[\s\S]*?</script>"#, in: text, with: " ")
        text = replacingPattern(#"<style\b[^>]*>[\s\S]*?</style>"#, in: text, with: " ")
        text = replacingPattern(#"<[^>]+>"#, in: text, with: " ")
        text = decodedHTMLEntities(text)
        return collapsedWhitespace(text)
    }

    /// Script bodies (Next.js RSC flight payload and similar) decoded into
    /// searchable text, for pages that do not server-render the meters.
    static func normalizedScriptPayloadText(from html: String) -> String {
        let bodies = capturedGroups(#"<script\b[^>]*>([\s\S]*?)</script>"#, in: html)
        guard !bodies.isEmpty else { return "" }
        var text = decodedJavaScriptEscapes(bodies.joined(separator: " "))
        text = replacingPattern(#"<!--[\s\S]*?-->"#, in: text, with: "")
        text = replacingPattern(#"<[^>]+>"#, in: text, with: " ")
        text = decodedHTMLEntities(text)
        return collapsedWhitespace(text)
    }

    private static func replacingPattern(_ pattern: String, in text: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }

    private static func capturedGroups(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, options: [], range: range).compactMap { match in
            guard match.numberOfRanges > 1, let captured = Range(match.range(at: 1), in: text) else { return nil }
            return String(text[captured])
        }
    }

    private static func replacingMatches(
        pattern: String,
        in text: String,
        transform: (NSString, NSTextCheckingResult) -> String?
    ) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern) else { return text }
        let nsText = text as NSString
        let matches = regex.matches(in: text, options: [], range: NSRange(location: 0, length: nsText.length))
        guard !matches.isEmpty else { return text }
        var result = ""
        var cursor = 0
        for match in matches {
            result += nsText.substring(with: NSRange(location: cursor, length: match.range.location - cursor))
            result += transform(nsText, match) ?? nsText.substring(with: match.range)
            cursor = match.range.location + match.range.length
        }
        result += nsText.substring(from: cursor)
        return result
    }

    private static func decodedHTMLEntities(_ text: String) -> String {
        var result = replacingMatches(pattern: #"&#(x[0-9a-fA-F]+|[0-9]+);"#, in: text) { nsText, match in
            let token = nsText.substring(with: match.range(at: 1))
            let value: UInt32? = token.lowercased().hasPrefix("x")
                ? UInt32(token.dropFirst(), radix: 16)
                : UInt32(token)
            guard let value, let scalar = UnicodeScalar(value) else { return nil }
            return String(Character(scalar))
        }
        // &amp; decodes last so double-encoded entities stay literal text.
        let named: [(String, String)] = [
            ("&nbsp;", " "), ("&euro;", "€"), ("&pound;", "£"),
            ("&lt;", "<"), ("&gt;", ">"), ("&quot;", "\""),
            ("&apos;", "'"), ("&amp;", "&")
        ]
        for (entity, replacement) in named {
            result = result.replacingOccurrences(of: entity, with: replacement, options: .caseInsensitive)
        }
        return result
    }

    private static func decodedJavaScriptEscapes(_ text: String) -> String {
        var result = replacingMatches(pattern: #"\\u([0-9a-fA-F]{4})"#, in: text) { nsText, match in
            guard let value = UInt32(nsText.substring(with: match.range(at: 1)), radix: 16),
                  let scalar = UnicodeScalar(value) else { return nil }
            return String(Character(scalar))
        }
        // Backslash-backslash decodes last so it cannot manufacture new escapes.
        let simple: [(String, String)] = [
            ("\\\"", "\""), ("\\/", "/"), ("\\n", " "), ("\\t", " "), ("\\r", " "), ("\\\\", "\\")
        ]
        for (escapeSequence, replacement) in simple {
            result = result.replacingOccurrences(of: escapeSequence, with: replacement)
        }
        return result
    }

    private static func collapsedWhitespace(_ text: String) -> String {
        text.components(separatedBy: .whitespacesAndNewlines)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    // MARK: Field extraction

    static func extractCurrencyAmounts(from chunk: String) -> [Double] {
        guard let regex = try? NSRegularExpression(
            pattern: #"(?:€|\$|£|EUR|USD|GBP)\s*([0-9][0-9,]*(?:\.[0-9]+)?)"#,
            options: [.caseInsensitive]
        ) else {
            return []
        }
        let nsRange = NSRange(chunk.startIndex..<chunk.endIndex, in: chunk)
        let matches = regex.matches(in: chunk, options: [], range: nsRange)
        return matches.compactMap { match -> Double? in
            guard match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: chunk) else { return nil }
            return Double(chunk[range].replacingOccurrences(of: ",", with: ""))
        }
    }

    /// The currency of the first symbol-plus-number match. A lone symbol is
    /// not evidence: RSC flight payloads use `"$"` as an element marker.
    static func detectedCurrency(in block: String) -> String? {
        guard let regex = try? NSRegularExpression(
            pattern: #"(€|\$|£|EUR|USD|GBP)\s*[0-9]"#,
            options: [.caseInsensitive]
        ) else {
            return nil
        }
        let nsRange = NSRange(block.startIndex..<block.endIndex, in: block)
        guard let match = regex.firstMatch(in: block, options: [], range: nsRange),
              match.numberOfRanges > 1,
              let symbolRange = Range(match.range(at: 1), in: block) else {
            return nil
        }
        switch block[symbolRange].uppercased() {
        case "€", "EUR": return "EUR"
        case "£", "GBP": return "GBP"
        default: return "USD"
        }
    }

    static func fallbackCurrency(in text: String) -> String {
        if text.contains("€") { return "EUR" }
        if text.contains("$") { return "USD" }
        if text.contains("£") { return "GBP" }
        return "EUR"
    }

    private static func planName(in text: String) -> String? {
        if let plan = firstMatch(in: text, pattern: #"current plan\s+(pro|team|enterprise|free)\b"#) {
            return plan.capitalized
        }
        if let plan = firstMatch(in: text, pattern: #"\b(pro|team|enterprise|free)\b\s+active\b"#) {
            return plan.capitalized
        }
        return nil
    }

    static func extractResetDate(from chunk: String, now: Date) -> Date? {
        if let daysMatch = firstMatch(in: chunk, pattern: #"(?:[Rr]esets?\s+in\s+([0-9]+)\s*(?:days?|d))"#),
           let days = Double(daysMatch) {
            return now.addingTimeInterval(days * 86400)
        }
        if let hoursMatch = firstMatch(in: chunk, pattern: #"(?:[Rr]esets?\s+in\s+([0-9]+)\s*(?:hours?|hrs?|h))"#),
           let hours = Double(hoursMatch) {
            return now.addingTimeInterval(hours * 3600)
        }
        return nil
    }

    private static func firstMatch(in text: String, pattern: String) -> String? {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
         }
        let nsRange = NSRange(text.startIndex..<text.endIndex, in: text)
        guard let match = regex.firstMatch(in: text, options: [], range: nsRange) else {
            return nil
         }
        if match.numberOfRanges > 1, let range = Range(match.range(at: 1), in: text) {
            return String(text[range])
         }
        return nil
     }
}

