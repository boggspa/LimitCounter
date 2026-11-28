import Foundation
import WidgetKit
import SwiftUI
import Combine

/// Reads and writes normalized QuotaSnapshot data to the shared App Group container.
/// Both the main app and widget extension use this class.
/// No credentials or raw API responses are ever stored here.

// MARK: - ProviderMonthlyBudgetStore

@MainActor
public final class ProviderMonthlyBudgetStore: ObservableObject {
    public static let shared = ProviderMonthlyBudgetStore()

    private let appGroupID = "group.com.chrisizatt.LLMUsageCounter"
    private let budgetsKey = "providerMonthlyBudgetsUSD"
    private let defaultsOverride: UserDefaults?

    @Published private var budgetsUSD: [ProviderID: Double]

    private var defaults: UserDefaults {
        if let defaultsOverride { return defaultsOverride }
        return UserDefaults(suiteName: appGroupID) ?? .standard
    }

    public convenience init(defaults: UserDefaults) {
        self.init(defaultsProvider: defaults)
    }

    private init(defaultsProvider: UserDefaults? = nil) {
        self.defaultsOverride = defaultsProvider
        let resolvedDefaults = defaultsProvider ?? (UserDefaults(suiteName: appGroupID) ?? .standard)
        self.budgetsUSD = Self.loadBudgets(from: resolvedDefaults, key: budgetsKey)
    }

    public func budgetUSD(for providerID: ProviderID) -> Double? {
        budgetsUSD[providerID]
    }

    public func setBudgetUSD(_ amount: Double?, for providerID: ProviderID) {
        if let amount, Self.isValidBudget(amount) {
            budgetsUSD[providerID] = amount
        } else {
            budgetsUSD.removeValue(forKey: providerID)
        }
        save()
    }

    public func formattedBudgetText(for providerID: ProviderID) -> String {
        guard let amount = budgetUSD(for: providerID) else { return "" }
        if amount.rounded() == amount {
            return String(format: "%.0f", amount)
        }
        return String(format: "%.2f", amount)
    }

    public static func parsedBudgetUSD(from text: String) -> Double? {
        let cleaned = text
            .replacingOccurrences(of: "$", with: "")
            .replacingOccurrences(of: ",", with: "")
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !cleaned.isEmpty, let amount = Double(cleaned), isValidBudget(amount) else {
            return nil
        }

        return amount
    }

    public nonisolated static func nonisolatedBudgetUSD(for providerID: ProviderID) -> Double? {
        let appGroupID = "group.com.chrisizatt.LLMUsageCounter"
        let budgetsKey = "providerMonthlyBudgetsUSD"
        let defaults = UserDefaults(suiteName: appGroupID) ?? .standard
        return loadBudgets(from: defaults, key: budgetsKey)[providerID]
    }

    private nonisolated static func loadBudgets(from defaults: UserDefaults, key: String) -> [ProviderID: Double] {
        let stored = defaults.dictionary(forKey: key) ?? [:]
        return stored.reduce(into: [ProviderID: Double]()) { partial, item in
            guard let providerID = ProviderID(rawValue: item.key) else { return }

            let amount: Double?
            if let double = item.value as? Double {
                amount = double
            } else if let number = item.value as? NSNumber {
                amount = number.doubleValue
            } else {
                amount = nil
            }

            guard let amount, isValidBudget(amount) else { return }
            partial[providerID] = amount
        }
    }

    private nonisolated static func isValidBudget(_ amount: Double) -> Bool {
        amount.isFinite && amount > 0
    }

    private func save() {
        let stored = budgetsUSD.reduce(into: [String: Double]()) { partial, item in
            guard Self.isValidBudget(item.value) else { return }
            partial[item.key.rawValue] = item.value
        }
        defaults.set(stored, forKey: budgetsKey)
        WidgetCenter.shared.reloadAllTimelines()
        objectWillChange.send()
    }
}

