import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - String

extension String {
    var nilIfEmpty: String? { isEmpty ? nil : self }
}


// MARK: - MistralAdminUsageResult

struct MistralAdminUsageResult {
    let totalSpend: Double
    let totalSpendIsComplete: Bool
    let vibeSpend: Double?
    let currency: String
    let periodStart: Date?
    let periodEnd: Date?
}


// MARK: - MistralAdminUsageParser

enum MistralAdminUsageParser {
    private static let categories = [
        "chat", "completion", "ocr", "audio", "audio_characters", "connectors",
        "libraries_api", "fine_tuning", "vibe_usage"
    ]
    private static let costFields = ["cost", "amount", "total_cost", "totalCost", "spend", "total", "cost_amount"]

    static func parse(data: Data) -> MistralAdminUsageResult? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        var envelopes = [root]
        for key in ["usage", "data", "categories", "breakdown"] {
            if let nested = root[key] as? [String: Any] { envelopes.append(nested) }
        }

        var categoryCosts: [String: Double] = [:]
        var hasUnparsedCategory = false
        for category in categories {
            var categoryWasPresent = false
            for envelope in envelopes where categoryCosts[category] == nil {
                guard envelope.keys.contains(category) else { continue }
                categoryWasPresent = true
                if let cost = readCost(envelope[category]) { categoryCosts[category] = cost }
            }
            if categoryWasPresent, categoryCosts[category] == nil { hasUnparsedCategory = true }
        }

        let declared = readCost(root["total"])
            ?? readCost(root["total_cost"])
            ?? readCost(root["totalCost"])
        guard declared != nil || !categoryCosts.isEmpty else { return nil }
        let total = declared ?? categoryCosts.values.reduce(0, +)
        let currency = currencyCode(from: root)
        return MistralAdminUsageResult(
            totalSpend: total,
            totalSpendIsComplete: declared != nil || !hasUnparsedCategory,
            vibeSpend: categoryCosts["vibe_usage"],
            currency: currency,
            periodStart: ProviderDateParser.parse(root["start_date"] as? String),
            periodEnd: ProviderDateParser.parse(root["end_date"] as? String)
        )
    }

    private static func readCost(_ value: Any?) -> Double? {
        if let value = value as? NSNumber, value.doubleValue >= 0 { return value.doubleValue }
        if let value = value as? String, let number = Double(value), number >= 0 { return number }
        guard let object = value as? [String: Any] else { return nil }
        for field in costFields {
            if let result = readCost(object[field]) { return result }
        }
        return nil
    }

    private static func currencyCode(from root: [String: Any]) -> String {
        if let value = (root["currency"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !value.isEmpty {
            return value.uppercased()
        }
        switch (root["currency_symbol"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines) {
        case "$": return "USD"
        case "£": return "GBP"
        case "€": return "EUR"
        default: return "billing units"
        }
    }
}


// MARK: - MistralAdminUsageClient

struct MistralAdminUsageClient {
    func fetch(apiKey: String, now: Date = Date()) async -> MistralAdminUsageResult? {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        let month = calendar.component(.month, from: now)
        let year = calendar.component(.year, from: now)
        guard var components = URLComponents(string: "https://api.mistral.ai/v1/admin/usage") else {
            return nil
        }
        components.queryItems = [
            URLQueryItem(name: "month", value: String(month)),
            URLQueryItem(name: "year", value: String(year))
        ]
        guard let url = components.url else { return nil }
        var request = URLRequest(url: url, timeoutInterval: 10)
        request.setValue(apiKey, forHTTPHeaderField: "x-api-key")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse,
                  (200..<300).contains(http.statusCode),
                  data.count <= 1_048_576 else {
                return nil
            }
            return MistralAdminUsageParser.parse(data: data)
        } catch {
            return nil
        }
    }
}

