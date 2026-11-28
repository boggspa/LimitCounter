import CryptoKit
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif


// MARK: - QuotaStat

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


// MARK: - QuotaBalance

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


// MARK: - QuotaUsageCredits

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


// MARK: - QuotaAPIUsageReport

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


// MARK: - QuotaAvailableResets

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

