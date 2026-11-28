import Foundation
import WidgetKit
import SwiftUI
import Combine

/// Reads and writes normalized QuotaSnapshot data to the shared App Group container.
/// Both the main app and widget extension use this class.
/// No credentials or raw API responses are ever stored here.
// MARK: - ProviderCardOrderStore

@MainActor
public final class ProviderCardOrderStore: ObservableObject {
    public static let shared = ProviderCardOrderStore()

    private let appGroupID = "group.com.chrisizatt.LLMUsageCounter"
    private let orderedProvidersKey = "dashboardCardProviderOrder"
    private let defaultsOverride: UserDefaults?

    /// Every orderable provider once, plus any other account the user has
    /// dragged a card of, by `ProviderAccountKey.rawValue`. A provider's own
    /// entry is its primary account, so the list reads exactly as it did
    /// before accounts existed; the widget and menu bar still read providers
    /// from it and skip the account entries.
    @Published private var orderedKeys: [String]

    private var orderedProviderIDs: [ProviderID] {
        orderedKeys.compactMap(ProviderID.init(rawValue:))
    }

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
        let stored = resolvedDefaults.array(forKey: orderedProvidersKey) as? [String] ?? []
        self.orderedKeys = Self.normalizedKeys(from: stored)
    }

    /// The full, normalized card order — every orderable dashboard
    /// card, newest providers included, in the order the user sees.
    public var orderedCards: [ProviderID] {
        orderedProviderIDs
    }

    /// `cards`, one per account, in dashboard order.
    ///
    /// A provider's primary account sits at the provider's place. Another
    /// account sits wherever its card was last dropped, and until then
    /// straight after its provider's primary.
    public func sortedCards(_ cards: [ProviderAccountKey]) -> [ProviderAccountKey] {
        let positions = Dictionary(
            orderedKeys.enumerated().map { ($1, $0) },
            uniquingKeysWith: { first, _ in first }
        )
        func position(_ card: ProviderAccountKey) -> Double {
            if let index = positions[card.rawValue] { return Double(index) }
            if let index = positions[card.providerID.rawValue] { return Double(index) + 0.5 }
            return .greatestFiniteMagnitude
        }
        return cards.enumerated().sorted { lhs, rhs in
            let (left, right) = (position(lhs.element), position(rhs.element))
            if left != right { return left < right }
            if lhs.element.slot != rhs.element.slot { return lhs.element.slot < rhs.element.slot }
            return lhs.offset < rhs.offset
        }
        .map(\.element)
    }

    /// Moves `card` into a gap between the cards on screen: before the
    /// `gap`-th of the *other* cards in `visible`, or after the last of them
    /// when `gap` is past the end. Cards that are not on screen keep their
    /// places in the saved order.
    public func move(_ card: ProviderAccountKey, toGap gap: Int, among visible: [ProviderAccountKey]) {
        let current = sortedCards(Array(Set(visible)))
        guard current.contains(card) else { return }

        var others = current.filter { $0 != card }
        others.insert(card, at: min(max(gap, 0), others.count))
        guard others != current else { return }

        // Give every card on screen an entry of its own, in the order they
        // show, so the new order can be written slot for slot.
        var keys = orderedKeys
        for (index, visibleCard) in current.enumerated() where !keys.contains(visibleCard.rawValue) {
            let previous = index > 0 ? keys.firstIndex(of: current[index - 1].rawValue) : nil
            let providerEntry = keys.firstIndex(of: visibleCard.providerID.rawValue)
            let insertion = previous.map { $0 + 1 } ?? providerEntry.map { $0 + 1 } ?? keys.count
            keys.insert(visibleCard.rawValue, at: insertion)
        }
        let visibleKeys = Set(current.map(\.rawValue))
        let slots = keys.indices.filter { visibleKeys.contains(keys[$0]) }
        for (slot, movedCard) in zip(slots, others) {
            keys[slot] = movedCard.rawValue
        }

        let normalized = Self.normalizedKeys(from: keys)
        guard normalized != orderedKeys else { return }
        orderedKeys = normalized
        save()
    }

    public func rank(for providerID: ProviderID) -> Int {
        orderedProviderIDs.firstIndex(of: providerID) ?? Int.max
    }

    /// Provides a way to check rank from non-isolated contexts (like widgets)
    /// without hopping to the MainActor. Reads directly from UserDefaults.
    public nonisolated static func nonisolatedRank(for providerID: ProviderID) -> Int {
        let appGroupID = "group.com.chrisizatt.LLMUsageCounter"
        let orderedProvidersKey = "dashboardCardProviderOrder"
        let stored = (UserDefaults(suiteName: appGroupID) ?? .standard)
            .array(forKey: orderedProvidersKey) as? [String] ?? []

        let currentOrder = ProviderCardOrderStore.normalizedOrder(
            from: stored.compactMap(ProviderID.init(rawValue:))
        )
        return currentOrder.firstIndex(of: providerID) ?? Int.max
    }

    /// Moves `providerID` next to `targetProviderID`, picking the side
    /// that matches the drag direction: a card dragged downwards lands
    /// *after* the card it was dropped on, a card dragged upwards lands
    /// *before* it.
    ///
    /// Insert-before-only reordering could never place a card in the
    /// final slot, so the bottom of the dashboard behaved like a wall.
    public func move(_ providerID: ProviderID, toward targetProviderID: ProviderID) {
        guard providerID != targetProviderID else { return }

        let providers = orderedProviderIDs
        guard
            let sourceIndex = providers.firstIndex(of: providerID),
            let targetIndex = providers.firstIndex(of: targetProviderID)
        else {
            return
        }
        let others = providers.filter { $0 != providerID }
        guard let landingIndex = others.firstIndex(of: targetProviderID) else { return }
        move(
            .primary(providerID),
            toGap: sourceIndex < targetIndex ? landingIndex + 1 : landingIndex,
            among: providers.map(ProviderAccountKey.primary)
        )
    }

    public func syncKnownProviders(_ providerIDs: [ProviderID]) {
        let mergedOrder = Self.normalizedKeys(from: orderedKeys + providerIDs.map(\.rawValue))
        guard mergedOrder != orderedKeys else { return }
        orderedKeys = mergedOrder
        save()
    }

    private func save() {
        defaults.set(orderedKeys, forKey: orderedProvidersKey)
    }

    /// `normalizedOrder` for the saved list, keeping the entries of other
    /// accounts where they are and dropping anything unreadable.
    private static func normalizedKeys(from keys: [String]) -> [String] {
        var seen = Set<String>()
        var normalized: [String] = []
        for key in keys where !seen.contains(key) {
            if let providerID = ProviderID(rawValue: key) {
                guard providerID.isOrderableDashboardCard else { continue }
            } else {
                guard let account = ProviderAccountKey(rawValue: key),
                      !account.isPrimary,
                      account.providerID.isOrderableDashboardCard else { continue }
            }
            seen.insert(key)
            normalized.append(key)
        }
        for providerID in normalizedOrder(from: []) where !seen.contains(providerID.rawValue) {
            seen.insert(providerID.rawValue)
            normalized.append(providerID.rawValue)
        }
        return normalized
    }

    /// Produces the canonical order: the user's saved order first, then
    /// the curated defaults, then — as a safety net — any remaining
    /// orderable case. That last pass is what keeps a newly added
    /// provider from silently dropping to rank `Int.max`, which is how
    /// the OpenRouter/Qwen/MiMo/heatmap cards ended up pinned to the
    /// bottom of the dashboard and immovable.
    internal nonisolated static func normalizedOrder(from providerIDs: [ProviderID]) -> [ProviderID] {
        var ordered: [ProviderID] = []

        for providerID in providerIDs + defaultOrder + ProviderID.allCases
        where providerID.isOrderableDashboardCard && !ordered.contains(providerID) {
            ordered.append(providerID)
        }

        return ordered
    }

    private nonisolated static let defaultOrder: [ProviderID] = [
        .openai,
        .openaiAPI,
        .claude,
        .chatgpt,
        .devin,
        .cursor,
        .x,
        .gemini,
        .kimi,
        .antigravity,
        .grok,
        .mistral,
        .deepseek,
        .cerebras,
        .meta,
        .ollama,
        .openrouter,
        .qwen,
        .mimo,
        .minimax,
        // The activity heatmap is a footer-style card by default, but
        // it is draggable like any other card.
        .heatmap
    ]
}



// MARK: - Provider Accounts


