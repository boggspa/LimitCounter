import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif

// MARK: - Support
// MARK: - MistralVibeBudgetResolver

/// Resolves the subscription pool that Vibe Code actually consumes.
///
/// Mistral's subscription page now exposes the shared "Included monthly usage"
/// pool and a separate Vibe Code budget. Older Limit Counter credentials stored
/// the shared Pro allowance (EUR 25.50) as the Mistral meter's ceiling. Keep the
/// migration narrow: only the known legacy Pro/Team figure is rewritten, while
/// any other user-entered allowance remains authoritative.
enum MistralVibeBudgetResolver {
    private static let unitsPerUSD: [String: Double] = [
        "USD": 1,
        "EUR": 0.92,
        "GBP": 0.79
    ]

    private static let legacySharedPoolUSD = 27.8
    private static let legacySharedPoolEUR = 25.5
    private static let legacyTolerance = 0.05

    static func effectiveAllowance(
        rawAllowance: Double?,
        currency: String,
        planName: String?,
        configuredBudgetUSD: Double?
    ) -> Double? {
        if isLegacySharedPoolAllowance(rawAllowance, currency: currency, planName: planName) {
            return defaultAllowance(currency: currency, planName: planName, configuredBudgetUSD: configuredBudgetUSD)
        }
        if let rawAllowance, rawAllowance > 0 { return rawAllowance }
        return defaultAllowance(currency: currency, planName: planName, configuredBudgetUSD: configuredBudgetUSD)
    }

    static func defaultApiAllowance(
        rawAllowance: Double?,
        currency: String,
        planName: String?
    ) -> Double? {
        if let rawAllowance, rawAllowance > 0 { return rawAllowance }
        let normalizedPlan = planName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let isProOrTeam = normalizedPlan.contains("pro") || normalizedPlan.contains("team")
        let isFree = normalizedPlan.contains("free")
        let usdBudget = isProOrTeam ? 27.8 : (isFree || normalizedPlan.isEmpty ? 0.0 : 5.0)

        switch currency.uppercased() {
        case "EUR":
            return isProOrTeam ? 25.5 : (isFree || normalizedPlan.isEmpty ? 0.0 : 5.0 * 0.92)
        case "USD":
            return usdBudget
        case "GBP":
            return amountInCurrency(usdBudget, currency: "GBP")
        default:
            return amountInCurrency(usdBudget, currency: currency)
        }
    }

    /// The old anchor's spend belongs to the shared pool, not the new Vibe bar.
    /// Keep a larger manual value because it is likely a fresh Vibe-console
    /// reading entered after the budget split.
    static func shouldDiscardLegacyAnchor(
        rawAllowance: Double?,
        rawSpent: Double?,
        currency: String,
        planName: String?
    ) -> Bool {
        guard isLegacySharedPoolAllowance(rawAllowance, currency: currency, planName: planName) else {
            return false
        }
        guard let rawSpent else { return true }
        return rawSpent <= legacySharedPoolAllowance(currency: currency) + legacyTolerance
    }

    static func convert(_ amount: Double, from sourceCurrency: String, to targetCurrency: String) -> Double? {
        guard let sourceRate = unitsPerUSD[sourceCurrency.uppercased()],
              let targetRate = unitsPerUSD[targetCurrency.uppercased()] else {
            return nil
        }
        return amount / sourceRate * targetRate
    }

    static func amountInCurrency(_ usd: Double, currency: String) -> Double? {
        guard let rate = unitsPerUSD[currency.uppercased()] else { return nil }
        return usd * rate
    }

    private static func defaultAllowance(
        currency: String,
        planName: String?,
        configuredBudgetUSD: Double?
    ) -> Double? {
        if let configuredBudgetUSD, configuredBudgetUSD > 0,
           let configured = amountInCurrency(configuredBudgetUSD, currency: currency) {
            return configured
        }

        let normalizedPlan = planName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        let isProOrTeam = normalizedPlan.contains("pro") || normalizedPlan.contains("team")
        let isFree = normalizedPlan.contains("free")
        let usdBudget = isProOrTeam ? 278.0 : 9.25

        switch currency.uppercased() {
        case "EUR":
            return isProOrTeam ? 255 : (isFree || normalizedPlan.isEmpty ? 8.5 : usdBudget * 0.92)
        case "USD":
            return usdBudget
        case "GBP":
            return amountInCurrency(usdBudget, currency: "GBP")
        default:
            return nil
        }
    }

    private static func isLegacySharedPoolAllowance(
        _ rawAllowance: Double?,
        currency: String,
        planName: String?
    ) -> Bool {
        guard let rawAllowance, rawAllowance > 0 else { return false }
        let normalizedPlan = planName?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        guard normalizedPlan.contains("pro") || normalizedPlan.contains("team") else { return false }
        let expected = legacySharedPoolAllowance(currency: currency)
        return abs(rawAllowance - expected) <= max(legacyTolerance, expected * 0.01)
    }

    private static func legacySharedPoolAllowance(currency: String) -> Double {
        switch currency.uppercased() {
        case "EUR": return legacySharedPoolEUR
        case "USD": return legacySharedPoolUSD
        default: return legacySharedPoolUSD * (unitsPerUSD[currency.uppercased()] ?? 1)
        }
    }
}

enum MistralAnchorWatermarkStore {
    struct Adjustment {
        let spend: Double
        let localIncrement: Double
    }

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
    ) -> Adjustment {
        guard let conversionRate = unitsPerUSD[currency.uppercased()] else {
            return Adjustment(spend: anchoredSpend, localIncrement: 0)
        }
        let defaults = overrideDefaults ?? UserDefaults(suiteName: appGroupID) ?? .standard
        let keys = Keys(account: account)
        guard defaults.string(forKey: keys.signature) == signature else {
            defaults.set(signature, forKey: keys.signature)
            let recoveredIncrement = max(initialLocalIncrementUSD, 0)
            defaults.set(recoveredIncrement, forKey: keys.accumulatedCost)
            if let currentLocalSpendUSD {
                defaults.set(currentLocalSpendUSD, forKey: keys.localCost)
                defaults.set(monthKey(for: now), forKey: keys.localMonth)
                defaults.set(true, forKey: keys.hasBaseline)
            } else {
                defaults.removeObject(forKey: keys.localCost)
                defaults.removeObject(forKey: keys.localMonth)
                defaults.set(false, forKey: keys.hasBaseline)
            }
            return result(
                anchoredSpend: anchoredSpend,
                accumulatedUSD: recoveredIncrement,
                conversionRate: conversionRate
            )
        }

        var accumulated = defaults.double(forKey: keys.accumulatedCost)
        guard let currentLocalSpendUSD else {
            return result(
                anchoredSpend: anchoredSpend,
                accumulatedUSD: accumulated,
                conversionRate: conversionRate
            )
        }
        let currentMonth = monthKey(for: now)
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
            return result(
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

    private static func monthKey(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM"
        return formatter.string(from: date)
    }
}
