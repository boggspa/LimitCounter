import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - GrokLocalBillingLogReader

nonisolated extension GrokLocalBillingLogReader {

    struct BillingLogEntry: Decodable {
        let ts: String?
        let msg: String?
        let ctx: BillingContext?

        var messageContainsBillingConfig: Bool {
            msg?.localizedCaseInsensitiveContains("billing: fetched credits config") == true
        }
    }
    struct BillingContext: Decodable {
        let config: BillingConfig?
        let subscriptionTier: String?
    }
    // Grok's proto stores USD cents and omits `val` for an explicit zero.
    struct BillingCent: Decodable {
        let val: Double
        private enum CodingKeys: String, CodingKey { case val }
        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            if !container.contains(.val) {
                val = 0
            } else if let number = try? container.decode(Double.self, forKey: .val), number.isFinite {
                val = number
            } else if let text = try? container.decode(String.self, forKey: .val),
                      let number = Double(text), number.isFinite {
                val = number
            } else {
                throw DecodingError.dataCorruptedError(forKey: .val, in: container,
                                                       debugDescription: "Invalid Grok credit cents")
            }
        }
    }
    struct BillingConfig: Decodable {
        let creditUsagePercent: Double?
        let prepaidBalance: BillingCent?
        let currentPeriod: BillingPeriod?
        let billingPeriodStart: String?
        let billingPeriodEnd: String?

        private enum CodingKeys: String, CodingKey {
            case creditUsagePercent
            case prepaidBalance
            case currentPeriod
            case billingPeriodStart
            case billingPeriodEnd
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            creditUsagePercent = Self.decodeFlexibleDouble(container, .creditUsagePercent)
            prepaidBalance = try? container.decode(BillingCent.self, forKey: .prepaidBalance)
            currentPeriod = try container.decodeIfPresent(BillingPeriod.self, forKey: .currentPeriod)
            billingPeriodStart = try container.decodeIfPresent(String.self, forKey: .billingPeriodStart)
            billingPeriodEnd = try container.decodeIfPresent(String.self, forKey: .billingPeriodEnd)
        }

        private static func decodeFlexibleDouble(
            _ container: KeyedDecodingContainer<CodingKeys>,
            _ key: CodingKeys
        ) -> Double? {
            if let value = try? container.decodeIfPresent(Double.self, forKey: key) {
                return value
            }
            guard let string = try? container.decodeIfPresent(String.self, forKey: key) else {
                return nil
            }
            return Double(string.trimmingCharacters(in: .whitespacesAndNewlines))
        }
    }
    struct BillingPeriod: Decodable {
        let type: String?
        let start: String?
        let end: String?
    }
}
