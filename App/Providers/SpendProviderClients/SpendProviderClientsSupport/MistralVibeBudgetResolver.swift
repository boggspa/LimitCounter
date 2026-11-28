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



}

