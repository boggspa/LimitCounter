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


}
