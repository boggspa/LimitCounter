import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - OpenRouterSnapshotBuilder

/// Turns OpenRouter's key and credit readings into meters.
///
/// Prepaid credit leads, as a "Credit used" meter like DeepSeek's and
/// Cerebras's: exact and account-wide from `/credits` when a management key
/// can read it, or else this key's spend against the credit the user says
/// they loaded. A key with its own spending cap gets a meter for the cap's
/// current period.
enum OpenRouterSnapshotBuilder {
    static func snapshot(
        key: OpenRouterKeyData,
        credits: OpenRouterCreditsReading,
        creditLoaded: Double?,
        now: Date = Date()
    ) -> QuotaSnapshot {
        let usage = max(key.usage ?? 0, 0)
        var windows: [QuotaWindow] = []
        var balances: [QuotaBalance] = []
        var stats: [QuotaStat] = []
        var signals: [QuotaSignal] = []

        let creditsNote: String? = switch credits {
        case .rejected: "OpenRouter refused the management key"
        case .failed: "OpenRouter credits were unavailable"
        case .unavailable, .read: nil
        }

        if case .read(let account) = credits, account.totalCredits > 0 {
            let used = max(account.totalUsage, 0)
            windows.append(QuotaWindow(
                label: "Credit used",
                windowKind: .custom,
                used: used,
                total: account.totalCredits,
                unit: "USD",
                subtitle: "Official OpenRouter account credits"
            ))
            balances.append(QuotaBalance(
                label: "Credit remaining",
                amount: max(account.totalCredits - used, 0),
                unit: "USD",
                subtitle: "Official OpenRouter account credits"
            ))
        } else if let creditLoaded, creditLoaded > 0 {
            let subtitle = creditsNote.map { "\($0); using the credit you entered" }
                ?? "Credit you loaded minus this key's spend"
            windows.append(QuotaWindow(
                label: "Credit used",
                windowKind: .custom,
                used: usage,
                total: creditLoaded,
                unit: "USD",
                subtitle: subtitle
            ))
            balances.append(QuotaBalance(
                label: "Credit remaining",
                amount: max(creditLoaded - usage, 0),
                unit: "USD",
                subtitle: subtitle
            ))
        }

        if let limit = key.limit, limit > 0 {
            let period = OpenRouterLimitPeriod(key.limitReset)
            let remaining = key.limitRemaining.map { min(max($0, 0), limit) }
            // `usage` never resets, so a resetting cap reads its own period.
            let periodUsage = period.usage(in: key) ?? usage
            windows.append(QuotaWindow(
                label: "Key limit",
                windowKind: period.windowKind,
                used: remaining.map { limit - $0 } ?? min(periodUsage, limit),
                total: limit,
                resetDate: period.nextReset(after: now),
                unit: "USD",
                subtitle: period.subtitle
            ))
            balances.append(QuotaBalance(
                label: "Key limit remaining",
                amount: remaining ?? max(limit - periodUsage, 0),
                unit: "USD",
                subtitle: "Spending cap on this API key"
            ))
        }

        if windows.isEmpty {
            windows.append(QuotaWindow(
                label: "Total spend",
                windowKind: .monthly,
                used: usage,
                total: nil,
                resetDate: nil,
                unit: "USD",
                subtitle: creditsNote ?? "Official OpenRouter API"
            ))
        }

        // OpenRouter's usage periods are UTC, and its weeks start on Monday.
        let periodStats: [(String, Double?, String)] = [
            ("Today", key.usageDaily, "This key, current UTC day"),
            ("This week", key.usageWeekly, "This key, current UTC week"),
            ("This month", key.usageMonthly, "This key, current UTC month")
        ]
        for (label, value, subtitle) in periodStats {
            if let value {
                stats.append(QuotaStat(label: label, value: max(value, 0), unit: "USD", subtitle: subtitle))
            }
        }
        if !stats.isEmpty {
            stats.append(QuotaStat(label: "All time", value: usage, unit: "USD", subtitle: "This key"))
        }

        // The legacy field is documented to always report -1 now.
        if let rateLimit = key.rateLimit, let requests = rateLimit.requests, requests > 0,
           let interval = rateLimit.interval {
            stats.append(
                QuotaStat(
                    label: "Rate limit",
                    value: Double(requests),
                    unit: "req / \(interval)",
                    subtitle: "API rate limit"
                )
            )
        }

        // Add free tier signal if applicable
        if key.isFreeTier == true {
            signals.append(
                QuotaSignal(
                    kind: .unexpectedRecovery,
                    title: "Free tier",
                    message: "This key is on the OpenRouter free tier",
                    severity: .info
                )
            )
        }

        // Determine plan name
        // Sanitize label to avoid displaying API keys - use "API Credits" if label contains key material
        let safeLabel = key.label?.trimmingCharacters(in: CharacterSet.whitespacesAndNewlines)
        let isLikelyAPIKey = safeLabel?.hasPrefix("sk-") == true || safeLabel?.hasPrefix("sk-or-") == true
        let planName: String? = (isLikelyAPIKey || safeLabel?.isEmpty == true) ? "API Credits" : safeLabel

        return QuotaSnapshot(
            providerID: .openrouter,
            displayName: ProviderID.openrouter.snapshotDisplayName,
            planName: planName,
            windows: windows,
            stats: stats,
            balances: balances,
            signals: signals,
            events: [],
            analyticsBuckets: [],
            fetchState: .success,
            fetchedAt: now
        )
    }
}

