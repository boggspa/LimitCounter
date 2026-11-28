import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif

// MARK: - Support
// MARK: - SpendProviderCredentialField
enum SpendProviderCredentialField {
    static let manualSpent = "manualSpent"
    static let manualAllowance = "manualAllowance"
    static let mistralApiSpent = "mistralApiSpent"
    static let mistralApiAllowance = "mistralApiAllowance"
    static let manualCurrency = "manualCurrency"
    static let manualResetAt = "manualResetAt"
    static let manualCurrentBalance = "manualCurrentBalance"
    static let manualTopUpTotal = "manualTopUpTotal"
    static let manualPlanName = "manualPlanName"
    static let manualWeeklyUsedPercent = "manualWeeklyUsedPercent"
    static let anchorUpdatedAt = "anchorUpdatedAt"
    static let metaCookieHeader = "metaCookieHeader"
    static let museCliBookmark = "museCliBookmark"
    static let museCachedCurrentPercent = "museCachedCurrentPercent"
    static let museCachedCurrentResetAt = "museCachedCurrentResetAt"
    static let museCachedWeeklyPercent = "museCachedWeeklyPercent"
    static let museCachedWeeklyResetAt = "museCachedWeeklyResetAt"
    static let museCachedPlanName = "museCachedPlanName"
    static let museCachedAt = "museCachedAt"
    static let cerebrasCookieHeader = "cerebrasCookieHeader"
    static let cerebrasCachedBalance = "cerebrasCachedBalance"
    static let cerebrasCachedSpend = "cerebrasCachedSpend"
    static let cerebrasCachedCurrency = "cerebrasCachedCurrency"
    static let cerebrasCachedResetAt = "cerebrasCachedResetAt"
    static let browserSessionID = "browserSessionID"
    static let browserSessionURL = "browserSessionURL"
    static let cerebrasCachedAt = "cerebrasCachedAt"
    static let qwenCookieHeader = "qwenCookieHeader"
    static let mimoCookieHeader = "mimoCookieHeader"
    static let tokenPlanCachedUsedPercent = "tokenPlanCachedUsedPercent"
    static let tokenPlanCachedPlanName = "tokenPlanCachedPlanName"
    static let tokenPlanCachedResetAt = "tokenPlanCachedResetAt"
    static let tokenPlanCachedAt = "tokenPlanCachedAt"
    /// The period the meter reported at import time, so a cached reading keeps
    /// its label and its reset window instead of reverting to the default.
    static let tokenPlanCachedMeterPeriod = "tokenPlanCachedMeterPeriod"
}

enum ProviderDateParser {
    static func parse(_ value: String?) -> Date? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else { return nil }

        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = fractional.date(from: value) { return date }

        let plain = ISO8601DateFormatter()
        plain.formatOptions = [.withInternetDateTime]
        if let date = plain.date(from: value) { return date }

        for format in ["yyyy-MM-dd", "MM/dd/yyyy", "dd/MM/yyyy"] {
            let formatter = DateFormatter()
            formatter.locale = Locale(identifier: "en_US_POSIX")
            formatter.timeZone = TimeZone(secondsFromGMT: 0)
            formatter.dateFormat = format
            if let date = formatter.date(from: value) { return date }
        }
        return nil
    }

    static func isoString(_ date: Date) -> String {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.string(from: date)
    }
}

struct SecurityScopedCredentialAccess {
    let url: URL
    let stop: () -> Void

    static func resolve(
        credentials: ProviderCredential?,
        fallbackURL: URL? = nil
    ) -> SecurityScopedCredentialAccess? {
        if let bookmarkData = credentials?.bookmarkData
            ?? credentials?.extraFields?["bookmarkData"].flatMap({ Data(base64Encoded: $0) }) {
            var stale = false
            #if os(macOS)
            let options: URL.BookmarkResolutionOptions = .withSecurityScope
            #else
            let options: URL.BookmarkResolutionOptions = []
            #endif
            if let url = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: options,
                bookmarkDataIsStale: &stale
            ) {
                if stale { print("[SpendProvider] Security-scoped bookmark is stale") }
                let didStart = url.startAccessingSecurityScopedResource()
                return SecurityScopedCredentialAccess(url: url) {
                    if didStart { url.stopAccessingSecurityScopedResource() }
                }
            }
        }

        if let path = credentials?.normalizedCustomEndpoint {
            let url = URL(fileURLWithPath: path)
            let didStart = url.startAccessingSecurityScopedResource()
            return SecurityScopedCredentialAccess(url: url) {
                if didStart { url.stopAccessingSecurityScopedResource() }
            }
        }

        guard let fallbackURL else { return nil }
        return SecurityScopedCredentialAccess(url: fallbackURL, stop: {})
    }
}

struct MistralLocalUsageSummary {
    struct CostObservation {
        let timestamp: Date
        let costUSD: Double
    }

    let currentMonthCostUSD: Double
    let last30DaysCostUSD: Double
    let inputTokens: Double
    let outputTokens: Double
    let events: [UsageEvent]
    let analyticsBuckets: [UsageAnalyticsBucket]
    let costObservations: [CostObservation]

    func costUSD(since date: Date) -> Double {
        costObservations
            .filter { $0.timestamp > date }
            .reduce(0) { $0 + $1.costUSD }
    }
}

/// TaskWraith / AGBench Mistral catalogue rates (Vibe CLI DEFAULT_MODELS).
struct MistralModelRate: Equatable {
    let inputUsdPerMillion: Double
    let outputUsdPerMillion: Double

    static let medium = MistralModelRate(inputUsdPerMillion: 1.5, outputUsdPerMillion: 7.5)
    static let devstralSmall = MistralModelRate(inputUsdPerMillion: 0.1, outputUsdPerMillion: 0.3)

    /// Pricing lookup: aliases first, then exact seat ids, else fail-safe **medium**.
    static func lookup(_ model: String?) -> MistralModelRate {
        let trimmed = model?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? ""
        guard !trimmed.isEmpty, !trimmed.contains("/") else { return .medium }
        switch trimmed {
        case "devstral-small", "devstral-small-latest":
            return .devstralSmall
        case "mistral-medium-3.5", "mistral-vibe-cli-latest":
            return .medium
        default:
            return .medium
        }
    }

    func estimateUSD(inputTokens: Int, outputTokens: Int) -> Double {
        Double(max(inputTokens, 0)) / 1_000_000 * inputUsdPerMillion
            + Double(max(outputTokens, 0)) / 1_000_000 * outputUsdPerMillion
    }
}







