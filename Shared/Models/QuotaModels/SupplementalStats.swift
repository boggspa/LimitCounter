import CryptoKit
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Supplemental Stats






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

