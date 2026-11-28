import SwiftUI
import WidgetKit
#if os(macOS)
import AppKit
import UniformTypeIdentifiers
#elseif os(iOS)
import UIKit
#endif


// MARK: - ProviderCredentialView (extension)

extension ProviderCredentialView {
    @ViewBuilder
    var billingAnchorSection: some View {
        Section("Billing Anchor") {
            if providerID == .mistral {
                TextField(
                    "Vibe spend to date",
                    text: extraFieldBinding(SpendProviderCredentialField.manualSpent)
                )
                TextField(
                    "API & Studio spend to date (optional)",
                    text: extraFieldBinding(SpendProviderCredentialField.mistralApiSpent)
                )
                TextField(
                    "API & Studio budget (optional)",
                    text: extraFieldBinding(SpendProviderCredentialField.mistralApiAllowance)
                )
                TextField(
                    "Currency (USD, GBP, EUR)",
                    text: extraFieldBinding(SpendProviderCredentialField.manualCurrency, defaultValue: "EUR")
                )
                TextField(
                    "Billing reset (ISO date, optional)",
                    text: extraFieldBinding(SpendProviderCredentialField.manualResetAt)
                )
                TextField(
                    "Plan name (optional)",
                    text: extraFieldBinding(SpendProviderCredentialField.manualPlanName)
                )
                Text("Enter your current web readings for Vibe Code and API & Studio. Vibe Code spend will automatically track new local ~/.vibe sessions; leave spend blank for purely automatic estimates.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            } else if providerID == .meta {
                TextField(
                    "Meta console spend to date",
                    text: extraFieldBinding(SpendProviderCredentialField.manualSpent)
                )
                TextField(
                    "Preload credit",
                    text: extraFieldBinding(SpendProviderCredentialField.manualTopUpTotal)
                )
                TextField(
                    "Remaining balance",
                    text: extraFieldBinding(SpendProviderCredentialField.manualCurrentBalance)
                )
                TextField(
                    "Currency (USD, GBP, EUR)",
                    text: extraFieldBinding(SpendProviderCredentialField.manualCurrency, defaultValue: "USD")
                )
                TextField(
                    "Billing reset (ISO date, optional)",
                    text: extraFieldBinding(SpendProviderCredentialField.manualResetAt)
                )
                TextField(
                    "Plan name (optional)",
                    text: extraFieldBinding(SpendProviderCredentialField.manualPlanName)
                )
                Text("Console spend is optional. If unset, Limit Counter uses threshold−remaining when both are set, otherwise Muse-only from £0/$0. GBP/EUR remaining auto-decrements using Muse USD×FX. Enter the console Spend reading for best Mistral-style parity. Preload minus remaining is credit used.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
             } else if providerID == .deepseek {
                TextField(
                    "Total topped up",
                    text: extraFieldBinding(SpendProviderCredentialField.manualTopUpTotal)
                 )
                Text("Limit Counter subtracts the official live remaining balance from this cumulative top-up total to derive the credit-used meter. Update it whenever you add more credit.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
             } else if providerID == .openrouter {
                TextField(
                    "Total credit loaded (USD)",
                    text: extraFieldBinding(OpenRouterCredentialField.creditLoaded)
                )
                SecureField(
                    "Management key (optional)",
                    text: extraFieldBinding(OpenRouterCredentialField.managementKey)
                )
                Text("Enter the total credit you have loaded to see this key's spend as a credit meter, and update it after each top-up. A management key (OpenRouter → Settings → Management Keys) makes the meter exact and account-wide instead: Limit Counter reads your credits from `/api/v1/credits` and ignores the figure above. The management key stays in Keychain and is only sent to openrouter.ai.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
             } else if providerID == .qwen || providerID == .mimo {
                TextField(
                    "Quota used (%)",
                    text: extraFieldBinding(SpendProviderCredentialField.manualWeeklyUsedPercent)
                 )
                TextField(
                    "Plan reset (ISO date, optional)",
                    text: extraFieldBinding(SpendProviderCredentialField.manualResetAt)
                 )
                TextField(
                    "Plan name (optional)",
                    text: extraFieldBinding(SpendProviderCredentialField.manualPlanName)
                 )
                Text("Import the web session above for automatic tracking. Otherwise enter the dashboard's \"% Used\" reading as a manual anchor and update it after each check.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
             } else {
                TextField(
                    "Current balance",
                    text: extraFieldBinding(SpendProviderCredentialField.manualCurrentBalance)
                )
                TextField(
                    "Currency (USD, GBP, EUR)",
                    text: extraFieldBinding(SpendProviderCredentialField.manualCurrency, defaultValue: "USD")
                )
                TextField(
                    "Plan name (optional)",
                    text: extraFieldBinding(SpendProviderCredentialField.manualPlanName)
                )
                Text("Purchased credits are the optional field above. This manual balance is kept distinct from CSV-reported cost and TaskWraith price estimates.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .padding(.horizontal, 12)
        .listRowBackground(Color.white.opacity(0.04))
    }
}
