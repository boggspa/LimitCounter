import CryptoKit
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Supplemental Stats

public struct QuotaStat: Codable, Identifiable, Equatable, Hashable {
    public let id: UUID
    public let label: String
    public let value: Double
    public let unit: String
    public let subtitle: String?

    public var valueText: String {
        formattedMetricValue(value, unit: unit)
    }

    public init(
        id: UUID = UUID(),
        label: String,
        value: Double,
        unit: String,
        subtitle: String? = nil
    ) {
        self.id = id
        self.label = label
        self.value = value
        self.unit = unit
        self.subtitle = subtitle
    }
}

public struct QuotaBalance: Codable, Identifiable, Equatable, Hashable {
    public let id: UUID
    public let label: String
    public let amount: Double
    public let unit: String
    public let subtitle: String?
    public let resetDate: Date?

    public var valueText: String {
        // Some providers report a balance without a currency code. Retain
        // fractional credits instead of rounding small positive balances to 0.
        if unit.isEmpty {
            return amount.formatted(.number.precision(.fractionLength(0...6)))
        }
        let currency = unit.uppercased()
        if !["USD", "GBP", "EUR"].contains(currency), Locale.commonISOCurrencyCodes.contains(currency) {
            return amount.formatted(.currency(code: currency))
        }
        return formattedMetricValue(amount, unit: unit)
    }

    public init(
        id: UUID = UUID(),
        label: String,
        amount: Double,
        unit: String,
        subtitle: String? = nil,
        resetDate: Date? = nil
    ) {
        self.id = id
        self.label = label
        self.amount = amount
        self.unit = unit
        self.subtitle = subtitle
        self.resetDate = resetDate
    }
}

/// One remaining-credit readout per account, separate from resettable quota
/// windows. Its identity survives both balance refreshes and missing readings.
public struct QuotaUsageCredits: Identifiable, Equatable, Hashable {
    public let providerID: ProviderID
    public let accountSlot: String
    public let label: String
    public let balance: QuotaBalance?
    public let unavailableReason: String?
    /// Nil for the account's own credit balance. A named lane ("api-usage")
    /// is a second row for the same account that must keep its own identity
    /// and meter order.
    public var lane: String? = nil

    public var accountKey: ProviderAccountKey {
        ProviderAccountKey(providerID: providerID, slot: accountSlot)
    }

    public var id: String {
        let base = "usage-credits|\(accountKey.rawValue)"
        return lane.map { "\(base)|\($0)" } ?? base
    }
    public var valueText: String { balance?.valueText ?? "—" }
    public var detail: String {
        balance.map { balance in
            [balance.label, balance.subtitle].compactMap { $0 }.joined(separator: " · ")
        } ?? unavailableReason ?? "Credit balance not reported"
    }
}

/// The Console / organisation API bill for the current UTC calendar month,
/// read with an admin key the user stores beside the account's own
/// credential. It meters an API organisation, not the subscription the
/// account's windows meter, so it files as its own Usage Credits row
/// ("Claude · Console API") instead of folding into the account's balances.
/// Mirrors TaskWraith's API usage report lane so both apps describe the same
/// figure the same way.
public struct QuotaAPIUsageReport: Codable, Equatable, Hashable {
    /// Stable across refreshes so the derived balance keeps its identity.
    public let id: UUID
    /// "Console API" for Anthropic, "OpenAI API" for OpenAI.
    public let label: String
    /// Spend since periodStart, or nil when the report could not be read. A
    /// failed read is never shown as a zero.
    public let amount: Double?
    public let currency: String
    /// Where the figure came from and what it covers, for the row subtitle.
    public let detail: String
    public let periodStart: Date
    /// Next UTC month boundary for month-to-date reporting. A prepaid
    /// allocation continues across this boundary instead of resetting.
    public let periodEnd: Date
    public let fetchedAt: Date
    /// True when this is the last successful read, served because a newer
    /// read failed.
    public let isStale: Bool
    public let failureMessage: String?
    /// User-entered allocation covering this report's start date onward.
    /// This estimates remaining prepaid funds; it is not a provider balance.
    public let prepaidAmountUSD: Double?

    public init(
        id: UUID = UUID(),
        label: String,
        amount: Double?,
        currency: String,
        detail: String,
        periodStart: Date,
        periodEnd: Date,
        fetchedAt: Date,
        isStale: Bool = false,
        failureMessage: String? = nil,
        prepaidAmountUSD: Double? = nil
    ) {
        self.id = id
        self.label = label
        self.amount = amount
        self.currency = currency
        self.detail = detail
        self.periodStart = periodStart
        self.periodEnd = periodEnd
        self.fetchedAt = fetchedAt
        self.isStale = isStale
        self.failureMessage = failureMessage
        self.prepaidAmountUSD = prepaidAmountUSD
    }

    /// API spend, or the estimated remaining user-entered prepaid funds.
    public var balance: QuotaBalance? {
        guard let amount, amount.isFinite else { return nil }
        if let prepaidAmountUSD, prepaidAmountUSD.isFinite, prepaidAmountUSD >= 0, currency == "USD" {
            let spent = QuotaBalance(label: "Spend", amount: amount, unit: currency).valueText
            let prepaid = QuotaBalance(label: "Prepaid", amount: prepaidAmountUSD, unit: currency).valueText
            return QuotaBalance(
                id: id, label: "Estimated prepaid remaining",
                amount: max(prepaidAmountUSD - amount, 0), unit: currency,
                subtitle: "\(spent) spent of \(prepaid) prepaid · \(detail)\(isStale ? " · last successful read" : "")"
            )
        }
        return QuotaBalance(
            id: id,
            label: "API usage",
            amount: amount,
            unit: currency,
            subtitle: isStale ? "\(detail) · last successful read" : detail,
            resetDate: periodEnd
        )
    }

    public func markedStale() -> QuotaAPIUsageReport {
        QuotaAPIUsageReport(
            id: id, label: label, amount: amount, currency: currency, detail: detail,
            periodStart: periodStart, periodEnd: periodEnd, fetchedAt: fetchedAt,
            isStale: true, failureMessage: failureMessage, prepaidAmountUSD: prepaidAmountUSD
        )
    }

    public func withPrepaidAmountUSD(_ amount: Double?) -> QuotaAPIUsageReport {
        QuotaAPIUsageReport(
            id: id, label: label, amount: self.amount, currency: currency, detail: detail,
            periodStart: periodStart, periodEnd: periodEnd, fetchedAt: fetchedAt,
            isStale: isStale, failureMessage: failureMessage, prepaidAmountUSD: amount
        )
    }
}

/// Banked resets use the provider's existing summary, never a count of resets
/// inferred from quota drops. A missing summary is distinct from a known zero.
public struct QuotaAvailableResets: Identifiable, Equatable, Hashable {
    public let providerID: ProviderID
    public let accountSlot: String
    public let label: String
    public let summary: QuotaResetCreditSummary?

    public var accountKey: ProviderAccountKey {
        ProviderAccountKey(providerID: providerID, slot: accountSlot)
    }

    public var id: String { "resets-available|\(accountKey.rawValue)" }
    public var valueText: String { summary.map { String($0.availableCount) } ?? "—" }
    public var detail: String {
        guard let summary else { return "The provider has not reported a banked reset count." }
        return summary.statusLine() ?? "No banked resets available"
    }
}

public extension QuotaSnapshot {
    var availableResets: QuotaAvailableResets? {
        guard resetCredits != nil || fetchState != .notConfigured || hasContent else { return nil }
        guard resetCredits != nil || [.claude, .openai, .grok, .qwen].contains(providerID) else { return nil }
        return QuotaAvailableResets(providerID: providerID, accountSlot: accountSlot,
                                    label: accountDisplayName, summary: resetCredits)
    }

    /// Prefer the total remaining balance over its prepaid/granted components.
    /// Billing totals, local estimates, membership quota and banked resets are
    /// deliberately not interchangeable with spendable usage credits.
    var usageCredits: QuotaUsageCredits? {
        guard fetchState != .notConfigured || hasContent else { return nil }
        guard providerID != .openaiAPI, providerID != .kimi else { return nil }

        let preferredLabels = [
            "usage credits", "credits remaining", "credit remaining",
            "total available", "remaining balance", "current balance",
            "prepaid remaining", "extra usage balance"
        ]
        let balance = preferredLabels.lazy.compactMap { label in
            balances.first {
                $0.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == label
                    && $0.amount.isFinite
            }
        }.first

        let reason: String?
        switch providerID {
        case .grok:
            reason = "The connected Grok usage source has not reported a prepaid credit balance."
        case .minimax:
            reason = "Add or check the optional API key in Setup to read available MiniMax account credits."
        case .claude:
            reason = "Claude has not reported a prepaid credit balance. Check the account’s Extra usage settings."
        default:
            reason = nil
        }
        guard balance != nil || reason != nil else { return nil }
        return QuotaUsageCredits(
            providerID: providerID,
            accountSlot: accountSlot,
            label: accountDisplayName,
            balance: balance,
            unavailableReason: balance == nil ? reason : nil
        )
    }

    /// The admin-key cost report as its own Usage Credits row, beside the
    /// account's balance row: "Claude · Console API  $12.34".
    var apiUsageCredits: QuotaUsageCredits? {
        guard let report = apiUsage else { return nil }
        var label = "\(providerID.displayName) · \(report.label)"
        if let badge = accountBadgeText { label += " · \(badge)" }
        let balance = report.balance
        return QuotaUsageCredits(
            providerID: providerID,
            accountSlot: accountSlot,
            label: label,
            balance: balance,
            unavailableReason: balance == nil
                ? (report.failureMessage ?? "\(report.label) usage report unavailable.")
                : nil,
            lane: "api-usage"
        )
    }

    /// Every Usage Credits row this snapshot contributes, in display order.
    var usageCreditRows: [QuotaUsageCredits] {
        [usageCredits, apiUsageCredits].compactMap { $0 }
    }
}

