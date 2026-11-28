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
extension MistralVibeBudgetResolver {

    static let unitsPerUSD: [String: Double] = [
        "USD": 1,
        "EUR": 0.92,
        "GBP": 0.79
    ]
    static let legacySharedPoolUSD = 27.8
    static let legacySharedPoolEUR = 25.5
    static let legacyTolerance = 0.05
    static func defaultAllowance(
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
    static func isLegacySharedPoolAllowance(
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
    static func legacySharedPoolAllowance(currency: String) -> Double {
        switch currency.uppercased() {
        case "EUR": return legacySharedPoolEUR
        case "USD": return legacySharedPoolUSD
        default: return legacySharedPoolUSD * (unitsPerUSD[currency.uppercased()] ?? 1)
        }
    }
}
