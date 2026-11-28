import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - MistralAnchorWatermarkStore

enum MistralAnchorWatermarkStore {
    private static let appGroupID = "group.com.chrisizatt.LLMUsageCounter"

    /// One account's watermark. The primary account keeps the keys it has
    /// always used; a second account's anchor must not advance the first's.
    private struct Keys {
        let signature: String
        let localCost: String
        let localMonth: String
        let accumulatedCost: String
        let hasBaseline: String

        init(account: ProviderAccountKey) {
            let suffix = account.isPrimary ? "" : "#\(account.slot)"
            signature = "mistral.manualAnchor.signature\(suffix)"
            localCost = "mistral.manualAnchor.localCostUSD\(suffix)"
            localMonth = "mistral.manualAnchor.localCostMonth\(suffix)"
            accumulatedCost = "mistral.manualAnchor.accumulatedLocalCostUSD\(suffix)"
            hasBaseline = "mistral.manualAnchor.hasLocalBaseline\(suffix)"
        }

        var all: [String] { [signature, localCost, localMonth, accumulatedCost, hasBaseline] }
    }

    private static let unitsPerUSD: [String: Double] = [
        "USD": 1,
        "EUR": 0.92,
        "GBP": 0.79
    ]

    static func adjustment(
        anchoredSpend: Double,
        currentLocalSpendUSD: Double?,
        currency: String,
        signature: String,
        initialLocalIncrementUSD: Double = 0,
        now: Date = Date(),
        account: ProviderAccountKey = .primary(.mistral),
        defaults overrideDefaults: UserDefaults? = nil
    ) -> SpendAdjustment {
        guard let conversionRate = unitsPerUSD[currency.uppercased()] else {
            return SpendAdjustment(spend: anchoredSpend, localIncrement: 0)
        }
        let defaults = overrideDefaults ?? UserDefaults(suiteName: appGroupID) ?? .standard
        let keys = Keys(account: account)
        guard defaults.string(forKey: keys.signature) == signature else {
            defaults.set(signature, forKey: keys.signature)
            let recoveredIncrement = max(initialLocalIncrementUSD, 0)
            defaults.set(recoveredIncrement, forKey: keys.accumulatedCost)
            if let currentLocalSpendUSD {
                defaults.set(currentLocalSpendUSD, forKey: keys.localCost)
                defaults.set(SpendMonthKey.monthKey(for: now), forKey: keys.localMonth)
                defaults.set(true, forKey: keys.hasBaseline)
            } else {
                defaults.removeObject(forKey: keys.localCost)
                defaults.removeObject(forKey: keys.localMonth)
                defaults.set(false, forKey: keys.hasBaseline)
            }
            return SpendWatermarkMath.result(
                anchoredSpend: anchoredSpend,
                accumulatedUSD: recoveredIncrement,
                conversionRate: conversionRate
            )
        }

        var accumulated = defaults.double(forKey: keys.accumulatedCost)
        guard let currentLocalSpendUSD else {
            return SpendWatermarkMath.result(
                anchoredSpend: anchoredSpend,
                accumulatedUSD: accumulated,
                conversionRate: conversionRate
            )
        }
        let currentMonth = SpendMonthKey.monthKey(for: now)
        guard defaults.bool(forKey: keys.hasBaseline) else {
            if defaults.object(forKey: keys.localCost) != nil {
                let legacyBaseline = defaults.double(forKey: keys.localCost)
                accumulated += max(currentLocalSpendUSD - legacyBaseline, 0)
                defaults.set(accumulated, forKey: keys.accumulatedCost)
            } else if initialLocalIncrementUSD > accumulated {
                accumulated = initialLocalIncrementUSD
                defaults.set(accumulated, forKey: keys.accumulatedCost)
            }
            defaults.set(currentLocalSpendUSD, forKey: keys.localCost)
            defaults.set(currentMonth, forKey: keys.localMonth)
            defaults.set(true, forKey: keys.hasBaseline)
            return SpendWatermarkMath.result(
                anchoredSpend: anchoredSpend,
                accumulatedUSD: accumulated,
                conversionRate: conversionRate
            )
        }

        let previousLocalCost = defaults.double(forKey: keys.localCost)
        let storedLocalCost: Double
        if defaults.string(forKey: keys.localMonth) == currentMonth {
            accumulated += max(currentLocalSpendUSD - previousLocalCost, 0)
            storedLocalCost = max(currentLocalSpendUSD, previousLocalCost)
        } else {
            // The local month-to-date counter restarted. Preserve previously
            // accumulated post-anchor spend and begin with the new month.
            accumulated += currentLocalSpendUSD
            storedLocalCost = currentLocalSpendUSD
        }
        defaults.set(storedLocalCost, forKey: keys.localCost)
        defaults.set(currentMonth, forKey: keys.localMonth)
        defaults.set(accumulated, forKey: keys.accumulatedCost)
        return SpendWatermarkMath.result(
            anchoredSpend: anchoredSpend,
            accumulatedUSD: accumulated,
            conversionRate: conversionRate
        )
    }

    static func adjustedSpend(
        anchoredSpend: Double,
        currentLocalSpendUSD: Double?,
        currency: String,
        signature: String,
        initialLocalIncrementUSD: Double = 0,
        now: Date = Date(),
        account: ProviderAccountKey = .primary(.mistral),
        defaults overrideDefaults: UserDefaults? = nil
    ) -> Double {
        adjustment(
            anchoredSpend: anchoredSpend,
            currentLocalSpendUSD: currentLocalSpendUSD,
            currency: currency,
            signature: signature,
            initialLocalIncrementUSD: initialLocalIncrementUSD,
            now: now,
            account: account,
            defaults: overrideDefaults
        ).spend
    }

    /// Forgets a removed account's watermark.
    static func clear(for account: ProviderAccountKey, defaults overrideDefaults: UserDefaults? = nil) {
        let defaults = overrideDefaults ?? UserDefaults(suiteName: appGroupID) ?? .standard
        for key in Keys(account: account).all {
            defaults.removeObject(forKey: key)
        }
    }

}

