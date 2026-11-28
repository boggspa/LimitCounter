import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - MistralProviderClient (extension)

extension MistralProviderClient {

    /// Builds the API and Vibe meters, choosing the best source per meter:
    /// web subscription page, then Admin API split, then the manual anchor or
    /// local estimate. Each meter falls back independently so a partial web
    /// parse (one meter missing) cannot suppress the other meter's fallback.
    static func assembleMeters(
        webResult: MistralWebSubscriptionResult?,
        admin: MistralAdminUsageResult?,
        local: MistralLocalUsageSummary?,
        fields: [String: String],
        fallbackManualAllowance: Double? = nil,
        budgetUSD: Double? = nil,
        now: Date,
        account: ProviderAccountKey = .primary(.mistral),
        staleWebReadingNote: String? = nil,
        watermarkDefaults: UserDefaults? = nil
    ) -> MeterAssembly {
        let rawManualVibeAllowance = positiveDouble(fields[SpendProviderCredentialField.manualAllowance])
            ?? fallbackManualAllowance
        let rawManualVibeSpend = nonnegativeDouble(fields[SpendProviderCredentialField.manualSpent])
        let rawManualApiSpend = nonnegativeDouble(fields[SpendProviderCredentialField.mistralApiSpent])
        let rawManualApiAllowance = positiveDouble(fields[SpendProviderCredentialField.mistralApiAllowance])
        let manualCurrency = normalizedCurrency(fields[SpendProviderCredentialField.manualCurrency])
        let manualReset = ProviderDateParser.parse(fields[SpendProviderCredentialField.manualResetAt])
        let planName = fields[SpendProviderCredentialField.manualPlanName]

        let manualVibeAllowance = MistralVibeBudgetResolver.effectiveAllowance(
            rawAllowance: rawManualVibeAllowance,
            currency: manualCurrency,
            planName: planName,
            configuredBudgetUSD: budgetUSD
        )
        let manualApiAllowance = MistralVibeBudgetResolver.defaultApiAllowance(
            rawAllowance: rawManualApiAllowance,
            currency: manualCurrency,
            planName: planName
        )
        let discardedLegacyAnchor = MistralVibeBudgetResolver.shouldDiscardLegacyAnchor(
            rawAllowance: rawManualVibeAllowance,
            rawSpent: rawManualVibeSpend,
            currency: manualCurrency,
            planName: planName
        )
        let manualVibeSpend = discardedLegacyAnchor ? nil : rawManualVibeSpend

        var windows: [QuotaWindow] = []
        var signals: [QuotaSignal] = []

        // The Admin API only splits into two meters when it itemizes Vibe
        // spend. Its opaque-but-complete total still beats manual estimates,
        // but only when no web reading exists at all.
        let useAdminCombinedTotal = webResult == nil
            && admin?.vibeSpend == nil
            && admin?.totalSpendIsComplete == true

        if useAdminCombinedTotal, let admin {
            let adminVibeAllowance = manualVibeAllowance.flatMap {
                MistralVibeBudgetResolver.convert($0, from: manualCurrency, to: admin.currency)
            } ?? (admin.currency == "USD" ? budgetUSD : nil)
            windows.append(
                QuotaWindow(
                    label: "Mistral usage this billing period",
                    windowKind: .monthly,
                    used: admin.totalSpend,
                    total: adminVibeAllowance,
                    resetDate: admin.periodEnd ?? manualReset,
                    unit: admin.currency,
                    subtitle: "Official Mistral Admin API total"
                )
            )
            return MeterAssembly(windows: windows, signals: signals, planName: planName)
        }

        // API meter: web page, then Admin API split, then manual anchor.
        if let webResult, let apiSpent = webResult.apiSpent {
            let apiAllowance = webResult.apiAllowance
                ?? manualApiAllowance
                ?? MistralVibeBudgetResolver.defaultApiAllowance(rawAllowance: nil, currency: webResult.currency, planName: webResult.planName ?? planName)
            windows.append(
                QuotaWindow(
                    label: "API usage",
                    windowKind: .monthly,
                    used: apiSpent,
                    total: apiAllowance,
                    resetDate: webResult.periodEnd ?? manualReset,
                    unit: webResult.currency,
                    subtitle: staleWebReadingNote ?? "Available via the API and Studio"
                )
            )
        } else if let admin, let vibeSpend = admin.vibeSpend {
            let adminApiAllowance = manualApiAllowance.flatMap {
                MistralVibeBudgetResolver.convert($0, from: manualCurrency, to: admin.currency)
            } ?? MistralVibeBudgetResolver.defaultApiAllowance(rawAllowance: nil, currency: admin.currency, planName: planName)
            windows.append(
                QuotaWindow(
                    label: "API usage",
                    windowKind: .monthly,
                    used: max(0, admin.totalSpend - vibeSpend),
                    total: adminApiAllowance,
                    resetDate: admin.periodEnd ?? manualReset,
                    unit: admin.currency,
                    subtitle: "Available via the API and Studio"
                )
            )
        } else if let apiSpend = rawManualApiSpend {
            windows.append(
                QuotaWindow(
                    label: "API usage",
                    windowKind: .monthly,
                    used: apiSpend,
                    total: manualApiAllowance,
                    resetDate: manualReset,
                    unit: manualCurrency,
                    subtitle: "Available via the API and Studio"
                )
            )
        }

        // Vibe meter: web page, then Admin API split, then the manual anchor
        // advanced by the local watermark, then the pure local estimate.
        if let webResult, let vibeSpent = webResult.vibeSpent {
            let vibeAllowance = webResult.vibeAllowance
                ?? manualVibeAllowance
                ?? MistralVibeBudgetResolver.effectiveAllowance(rawAllowance: nil, currency: webResult.currency, planName: webResult.planName ?? planName, configuredBudgetUSD: budgetUSD)
            windows.append(
                QuotaWindow(
                    label: "Vibe Code usage",
                    windowKind: .monthly,
                    used: vibeSpent,
                    total: vibeAllowance,
                    resetDate: webResult.periodEnd ?? manualReset,
                    unit: webResult.currency,
                    subtitle: staleWebReadingNote ?? "Vibe Code includes extra monthly usage"
                )
            )
        } else if let admin, let vibeSpend = admin.vibeSpend {
            let adminVibeAllowance = manualVibeAllowance.flatMap {
                MistralVibeBudgetResolver.convert($0, from: manualCurrency, to: admin.currency)
            } ?? (admin.currency == "USD" ? budgetUSD : nil)
            windows.append(
                QuotaWindow(
                    label: "Vibe Code usage",
                    windowKind: .monthly,
                    used: vibeSpend,
                    total: adminVibeAllowance,
                    resetDate: admin.periodEnd ?? manualReset,
                    unit: admin.currency,
                    subtitle: "Vibe Code includes extra monthly usage"
                )
            )
        } else if let manualSpend = manualVibeSpend {
            if let manualReset, manualReset <= now {
                signals.append(
                    QuotaSignal(
                        kind: .scheduledReset,
                        title: "Billing anchor expired",
                        message: "Update the Mistral Vibe Code reading for the new billing cycle.",
                        severity: .info,
                        confidence: 1,
                        windowLabel: "Vibe Code usage",
                        detectedAt: now
                    )
                )
            } else {
                let baseSignature = fields[SpendProviderCredentialField.anchorUpdatedAt]
                    ?? "\(manualSpend)|\(rawManualVibeAllowance ?? 0)|\(manualReset?.timeIntervalSince1970 ?? 0)"
                // Doctrine version forces a watermark rebase when local cost math changes.
                let signature = "\(MistralVibeUsageReader.estimateDoctrineVersion)|\(baseSignature)"
                let anchorUpdatedAt = ProviderDateParser.parse(
                    fields[SpendProviderCredentialField.anchorUpdatedAt]
                )
                let adjustment = MistralAnchorWatermarkStore.adjustment(
                    anchoredSpend: manualSpend,
                    currentLocalSpendUSD: local?.currentMonthCostUSD,
                    currency: manualCurrency,
                    signature: signature,
                    initialLocalIncrementUSD: anchorUpdatedAt.map {
                        local?.costUSD(since: $0) ?? 0
                    } ?? 0,
                    now: now,
                    account: account,
                    defaults: watermarkDefaults
                )
                windows.append(
                    QuotaWindow(
                        label: "Vibe Code usage",
                        windowKind: .monthly,
                        used: adjustment.spend,
                        total: manualVibeAllowance,
                        resetDate: manualReset,
                        unit: manualCurrency,
                        subtitle: adjustment.localIncrement > 0
                            ? "Manual Vibe reading plus TaskWraith-style local estimate"
                            : "Vibe Code includes extra monthly usage"
                    )
                )
            }
        } else if let local {
            let localCurrency = manualCurrency
            let localSpend = MistralVibeBudgetResolver.amountInCurrency(
                local.currentMonthCostUSD,
                currency: localCurrency
            ) ?? local.currentMonthCostUSD
            windows.append(
                QuotaWindow(
                    label: "Vibe Code usage",
                    windowKind: .monthly,
                    used: localSpend,
                    total: manualVibeAllowance,
                    resetDate: manualReset,
                    unit: localCurrency,
                    subtitle: discardedLegacyAnchor
                        ? "TaskWraith-style local estimate; legacy shared-pool anchor ignored"
                        : "TaskWraith-style local estimate"
                )
            )
        }

        return MeterAssembly(
            windows: windows,
            signals: signals,
            planName: webResult?.planName ?? planName
        )
    }
}
