import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - DeepSeekBalanceResponse

struct DeepSeekBalanceResponse: Decodable {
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


// MARK: - DeepSeekBalanceObservation

struct DeepSeekBalanceObservation: Equatable {
    let isAvailable: Bool
    let currency: String
    let totalBalance: Double
    let grantedBalance: Double
    let toppedUpBalance: Double
}


// MARK: - DeepSeekBalanceParser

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


// MARK: - DeepSeekTopUpMeter

enum DeepSeekTopUpMeter {
    static func creditUsed(totalTopUp: Double?, currentBalance: Double) -> Double? {
        guard let totalTopUp, totalTopUp > 0 else { return nil }
        return min(max(totalTopUp - currentBalance, 0), totalTopUp)
    }
}


// MARK: - DeepSeekObservedSpendState

struct DeepSeekObservedSpendState: Codable, Equatable {
    var currency: String
    var monthKey: String
    var lastBalance: Double
    var observedSpend: Double
}


// MARK: - DeepSeekObservedSpendAccumulator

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


// MARK: - DeepSeekObservedSpendStore

enum DeepSeekObservedSpendStore {
    private static let appGroupID = "group.com.chrisizatt.LLMUsageCounter"
    private static let stateKey = "deepseek.observedSpend.state"

    static func record(balance: Double, currency: String, now: Date = Date()) -> Double {
        let defaults = UserDefaults(suiteName: appGroupID) ?? .standard
        let decoder = JSONDecoder()
        let encoder = JSONEncoder()
        let currentMonth = SpendMonthKey.monthKey(for: now)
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

}

