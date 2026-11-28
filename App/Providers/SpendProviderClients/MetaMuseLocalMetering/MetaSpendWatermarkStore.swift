import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif

// MARK: - Meta / Muse local metering

// MARK: - MetaSpendWatermarkStore

/// Accumulates post-anchor Muse projected spend on top of a Meta console "Spend to date" reading.
enum MetaSpendWatermarkStore {
    struct Adjustment {
        let spend: Double
        let localIncrement: Double
    }

    private static let appGroupID = "group.com.chrisizatt.LLMUsageCounter"
    private static let signatureKey = "meta.spendWatermark.signature"
    private static let localCostKey = "meta.spendWatermark.localCostUSD"
    private static let localMonthKey = "meta.spendWatermark.localCostMonth"
    private static let accumulatedCostKey = "meta.spendWatermark.accumulatedLocalCostUSD"
    private static let hasBaselineKey = "meta.spendWatermark.hasLocalBaseline"

    private static let unitsPerUSD: [String: Double] = [
        "USD": 1,
        "EUR": 0.92,
        "GBP": 0.79
    ]

    /// Converts a USD amount into the user's billing currency using the same rates as spend accumulation.
    static func amountInCurrency(_ usd: Double, currency: String) -> Double? {
        guard let rate = unitsPerUSD[currency.uppercased()] else { return nil }
        return usd * rate
    }

    static func adjustment(
        anchoredSpend: Double,
        currentLocalSpendUSD: Double?,
        currency: String,
        signature: String,
        initialLocalIncrementUSD: Double = 0,
        now: Date = Date(),
        defaults overrideDefaults: UserDefaults? = nil
    ) -> Adjustment {
        guard let conversionRate = unitsPerUSD[currency.uppercased()] else {
            return Adjustment(spend: anchoredSpend, localIncrement: 0)
        }
        let defaults = overrideDefaults ?? UserDefaults(suiteName: appGroupID) ?? .standard
        guard defaults.string(forKey: signatureKey) == signature else {
            defaults.set(signature, forKey: signatureKey)
            let recoveredIncrement = max(initialLocalIncrementUSD, 0)
            defaults.set(recoveredIncrement, forKey: accumulatedCostKey)
            if let currentLocalSpendUSD {
                defaults.set(currentLocalSpendUSD, forKey: localCostKey)
                defaults.set(monthKey(for: now), forKey: localMonthKey)
                defaults.set(true, forKey: hasBaselineKey)
            } else {
                defaults.removeObject(forKey: localCostKey)
                defaults.removeObject(forKey: localMonthKey)
                defaults.set(false, forKey: hasBaselineKey)
            }
            return result(
                anchoredSpend: anchoredSpend,
                accumulatedUSD: recoveredIncrement,
                conversionRate: conversionRate
            )
        }

        var accumulated = defaults.double(forKey: accumulatedCostKey)
        guard let currentLocalSpendUSD else {
            return result(
                anchoredSpend: anchoredSpend,
                accumulatedUSD: accumulated,
                conversionRate: conversionRate
            )
        }
        let currentMonth = monthKey(for: now)
        guard defaults.bool(forKey: hasBaselineKey) else {
            if defaults.object(forKey: localCostKey) != nil {
                let legacyBaseline = defaults.double(forKey: localCostKey)
                accumulated += max(currentLocalSpendUSD - legacyBaseline, 0)
                defaults.set(accumulated, forKey: accumulatedCostKey)
            } else if initialLocalIncrementUSD > accumulated {
                accumulated = initialLocalIncrementUSD
                defaults.set(accumulated, forKey: accumulatedCostKey)
            }
            defaults.set(currentLocalSpendUSD, forKey: localCostKey)
            defaults.set(currentMonth, forKey: localMonthKey)
            defaults.set(true, forKey: hasBaselineKey)
            return result(
                anchoredSpend: anchoredSpend,
                accumulatedUSD: accumulated,
                conversionRate: conversionRate
            )
        }

        let previousLocalCost = defaults.double(forKey: localCostKey)
        let storedLocalCost: Double
        if defaults.string(forKey: localMonthKey) == currentMonth {
            accumulated += max(currentLocalSpendUSD - previousLocalCost, 0)
            storedLocalCost = max(currentLocalSpendUSD, previousLocalCost)
        } else {
            // The local month-to-date counter restarted. Preserve previously
            // accumulated post-anchor spend and begin with the new month.
            accumulated += currentLocalSpendUSD
            storedLocalCost = currentLocalSpendUSD
        }
        defaults.set(storedLocalCost, forKey: localCostKey)
        defaults.set(currentMonth, forKey: localMonthKey)
        defaults.set(accumulated, forKey: accumulatedCostKey)
        return result(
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
        defaults overrideDefaults: UserDefaults? = nil
    ) -> Double {
        adjustment(
            anchoredSpend: anchoredSpend,
            currentLocalSpendUSD: currentLocalSpendUSD,
            currency: currency,
            signature: signature,
            initialLocalIncrementUSD: initialLocalIncrementUSD,
            now: now,
            defaults: overrideDefaults
        ).spend
    }

    private static func result(
        anchoredSpend: Double,
        accumulatedUSD: Double,
        conversionRate: Double
    ) -> Adjustment {
        let localIncrement = max(accumulatedUSD, 0) * conversionRate
        return Adjustment(
            spend: anchoredSpend + localIncrement,
            localIncrement: localIncrement
        )
    }

    /// Soft Meta budget resets on the local calendar month.
    private static func monthKey(for date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month], from: date)
        return String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
    }
}

/// Auto-decrements a manual Meta remaining-balance anchor by post-anchor Muse observed spend.
enum MetaRemainingWatermarkStore {
    struct Adjustment {
        let effectiveRemaining: Double
        /// Amount subtracted from remaining in billing currency (USD/EUR/GBP) due to local Muse spend since the anchor.
        let localDecrementUSD: Double
    }

    private static let appGroupID = "group.com.chrisizatt.LLMUsageCounter"
    private static let signatureKey = "meta.remainingWatermark.signature"
    private static let observedKey = "meta.remainingWatermark.observedMonthUSD"
    private static let monthKeyName = "meta.remainingWatermark.localMonth"
    private static let accumulatedKey = "meta.remainingWatermark.accumulatedDecrementUSD"

    /// Same FX table as `MetaSpendWatermarkStore` (USD=1, EUR=0.92, GBP=0.79).
    private static let unitsPerUSD: [String: Double] = [
        "USD": 1,
        "EUR": 0.92,
        "GBP": 0.79
    ]

    static func adjustment(
        anchoredRemaining: Double,
        currentObservedMonthUSD: Double?,
        currency: String,
        signature: String,
        now: Date = Date(),
        defaults overrideDefaults: UserDefaults? = nil
    ) -> Adjustment {
        // Unknown billing currency: keep the console remaining as-is (no auto-decrement).
        guard let conversionRate = unitsPerUSD[currency.uppercased()] else {
            return Adjustment(effectiveRemaining: max(0, anchoredRemaining), localDecrementUSD: 0)
        }
        let defaults = overrideDefaults ?? UserDefaults(suiteName: appGroupID) ?? .standard
        guard defaults.string(forKey: signatureKey) == signature else {
            defaults.set(signature, forKey: signatureKey)
            defaults.set(0.0, forKey: accumulatedKey)
            if let currentObservedMonthUSD {
                defaults.set(currentObservedMonthUSD, forKey: observedKey)
                defaults.set(monthKey(for: now), forKey: monthKeyName)
            } else {
                defaults.removeObject(forKey: observedKey)
                defaults.removeObject(forKey: monthKeyName)
            }
            return result(
                anchoredRemaining: anchoredRemaining,
                accumulatedUSD: 0,
                conversionRate: conversionRate
            )
        }

        var accumulated = max(defaults.double(forKey: accumulatedKey), 0)
        guard let currentObservedMonthUSD else {
            return result(
                anchoredRemaining: anchoredRemaining,
                accumulatedUSD: accumulated,
                conversionRate: conversionRate
            )
        }

        let currentMonth = monthKey(for: now)
        guard defaults.string(forKey: monthKeyName) == currentMonth else {
            // Local month-to-date restarted. Preserve previously accumulated drain and
            // treat the new month's observed MTD as a fresh increment from zero.
            accumulated += max(currentObservedMonthUSD, 0)
            defaults.set(accumulated, forKey: accumulatedKey)
            defaults.set(currentObservedMonthUSD, forKey: observedKey)
            defaults.set(currentMonth, forKey: monthKeyName)
            return result(
                anchoredRemaining: anchoredRemaining,
                accumulatedUSD: accumulated,
                conversionRate: conversionRate
            )
        }

        if defaults.object(forKey: observedKey) == nil {
            defaults.set(currentObservedMonthUSD, forKey: observedKey)
            return result(
                anchoredRemaining: anchoredRemaining,
                accumulatedUSD: accumulated,
                conversionRate: conversionRate
            )
        }

        let previousObserved = defaults.double(forKey: observedKey)
        accumulated += max(currentObservedMonthUSD - previousObserved, 0)
        let storedObserved = max(currentObservedMonthUSD, previousObserved)
        defaults.set(storedObserved, forKey: observedKey)
        defaults.set(currentMonth, forKey: monthKeyName)
        defaults.set(accumulated, forKey: accumulatedKey)
        return result(
            anchoredRemaining: anchoredRemaining,
            accumulatedUSD: accumulated,
            conversionRate: conversionRate
        )
    }

    private static func result(
        anchoredRemaining: Double,
        accumulatedUSD: Double,
        conversionRate: Double
    ) -> Adjustment {
        // Accumulated Muse deltas stay in USD; convert to billing currency for display.
        let localDecrementInCurrency = max(accumulatedUSD, 0) * conversionRate
        return Adjustment(
            effectiveRemaining: max(0, anchoredRemaining - localDecrementInCurrency),
            localDecrementUSD: localDecrementInCurrency
        )
    }

    private static func monthKey(for date: Date, calendar: Calendar = .current) -> String {
        let parts = calendar.dateComponents([.year, .month], from: date)
        return String(format: "%04d-%02d", parts.year ?? 0, parts.month ?? 0)
    }
}
