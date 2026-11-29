import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - MetaRemainingWatermarkStore

/// Auto-decrements a manual Meta remaining-balance anchor by post-anchor Muse observed spend.
enum MetaRemainingWatermarkStore {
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

    struct Adjustment {
        let effectiveRemaining: Double
        /// Amount subtracted from remaining in billing currency (USD/EUR/GBP) due to local Muse spend since the anchor.
        let localDecrementUSD: Double
    }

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
                defaults.set(MetaSpendWatermarkStore.monthKey(for: now), forKey: monthKeyName)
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

        let currentMonth = MetaSpendWatermarkStore.monthKey(for: now)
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

}

