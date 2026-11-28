import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - MistralWebSubscriptionClient (extension)

extension MistralWebSubscriptionClient {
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
    static let sectionStopLabels = [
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
    static let maximumBlockLength = 800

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
    static func isSignInPage(renderedText: String) -> Bool {
        renderedText.range(of: "Sign in to your account", options: .caseInsensitive) != nil
    }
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
    static func replacingPattern(_ pattern: String, in text: String, with template: String) -> String {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return text }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.stringByReplacingMatches(in: text, options: [], range: range, withTemplate: template)
    }
    static func capturedGroups(_ pattern: String, in text: String) -> [String] {
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else { return [] }
        let range = NSRange(text.startIndex..<text.endIndex, in: text)
        return regex.matches(in: text, options: [], range: range).compactMap { match in
            guard match.numberOfRanges > 1, let captured = Range(match.range(at: 1), in: text) else { return nil }
            return String(text[captured])
        }
    }
    static func replacingMatches(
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
    static func decodedHTMLEntities(_ text: String) -> String {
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
    static func decodedJavaScriptEscapes(_ text: String) -> String {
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
    static func collapsedWhitespace(_ text: String) -> String {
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
    static func planName(in text: String) -> String? {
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
    static func firstMatch(in text: String, pattern: String) -> String? {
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
