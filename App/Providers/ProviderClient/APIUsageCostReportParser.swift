import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - APIUsageCostReportParser

/// Pure page parsers for the two cost reports. Both fail closed: an amount
/// that cannot be read makes the whole page `nil`, never a zero, because a
/// fabricated $0.00 is the most dangerous wrong answer a spend readout can give.
enum APIUsageCostReportParser {
    /// `GET /v1/organizations/cost_report`: amounts are USD cents as decimal
    /// strings ("1234.5"), daily buckets, `has_more` / `next_page`.
    struct AnthropicPage: Equatable {
        let cents: Double
        let bucketCount: Int
        let lineItemCount: Int
        let nextPage: String?
    }

    /// `GET /v1/organization/costs`: each result carries
    /// `amount: { value, currency }` in whole currency units (dollars).
    struct OpenAIPage: Equatable {
        let total: Double
        let currency: String?
        let bucketCount: Int
        let lineItemCount: Int
        let nextPage: String?
    }

    /// Decimal string or JSON number; nil for anything else (including booleans).
    static func decimal(_ value: Any?) -> Double? {
        guard let value else { return nil }
        if let number = value as? NSNumber {
            guard CFGetTypeID(number) != CFBooleanGetTypeID() else { return nil }
            let double = number.doubleValue
            return double.isFinite ? double : nil
        }
        if let string = value as? String {
            let trimmed = string.trimmingCharacters(in: .whitespaces)
            guard trimmed.range(of: #"^-?\d+(?:\.\d+)?$"#, options: .regularExpression) != nil,
                  let double = Double(trimmed), double.isFinite else { return nil }
            return double
        }
        return nil
    }

    private static func nextPage(in object: [String: Any]) -> String? {
        guard (object["has_more"] as? Bool) == true,
              let page = object["next_page"] as? String, !page.isEmpty else { return nil }
        return page
    }

    static func anthropicPage(_ data: Data) -> AnthropicPage? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let buckets = object["data"] as? [Any] else { return nil }
        var cents = 0.0
        var lineItems = 0
        for bucket in buckets {
            guard let bucket = bucket as? [String: Any] else { return nil }
            guard let rawResults = bucket["results"], !(rawResults is NSNull) else { continue }
            guard let results = rawResults as? [Any] else { return nil }
            for result in results {
                guard let result = result as? [String: Any], let amount = decimal(result["amount"]) else { return nil }
                if let currency = result["currency"] as? String, currency.uppercased() != "USD" { return nil }
                cents += amount
                lineItems += 1
            }
        }
        return AnthropicPage(cents: cents, bucketCount: buckets.count, lineItemCount: lineItems, nextPage: nextPage(in: object))
    }

    static func openAIPage(_ data: Data) -> OpenAIPage? {
        guard let object = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let buckets = object["data"] as? [Any] else { return nil }
        var total = 0.0
        var currency: String?
        var lineItems = 0
        for bucket in buckets {
            guard let bucket = bucket as? [String: Any] else { return nil }
            guard let rawResults = bucket["results"], !(rawResults is NSNull) else { continue }
            guard let results = rawResults as? [Any] else { return nil }
            for result in results {
                guard let result = result as? [String: Any],
                      let amount = result["amount"] as? [String: Any],
                      let value = decimal(amount["value"]) else { return nil }
                if let unit = (amount["currency"] as? String)?.trimmingCharacters(in: .whitespaces), !unit.isEmpty {
                    let normalized = unit.uppercased()
                    if let currency, currency != normalized { return nil }
                    currency = normalized
                }
                total += value
                lineItems += 1
            }
        }
        return OpenAIPage(total: total, currency: currency, bucketCount: buckets.count,
                          lineItemCount: lineItems, nextPage: nextPage(in: object))
    }
}

