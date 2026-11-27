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

/// Remembers the order the user dragged individual usage *meters* into, inside
/// the two compact dashboard layouts.
///
/// `ProviderCardOrderStore` orders whole provider cards; this orders the quota
/// windows within one compact block, which is a different question — a user who
/// wants their weekly meter above their five-hour one is not saying anything
/// about which provider comes first.
///
/// Orders are namespaced by *scope* rather than stored as one flat list. The
/// same meter appears in both compact layouts, and in "Period" it sits beside
/// other providers' meters rather than beside its own, so a rank that makes
/// sense in one is meaningless in the other. Sharing a list would let a drag in
/// one layout silently scramble the other.
@MainActor
public final class MeterOrderStore: ObservableObject {
    public static let shared = MeterOrderStore()
    /// Credit rows have no reset period and keep an independent Period order.
    public nonisolated static let scopeForUsageCredits = "usage-credits"
    public nonisolated static let scopeForAvailableResets = "resets-available"

    private let appGroupID = "group.com.chrisizatt.LLMUsageCounter"
    private let orderedMetersKey = "dashboardMeterOrder"
    private let defaultsOverride: UserDefaults?

    @Published private var ordersByScope: [String: [String]]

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
        let stored = resolvedDefaults.dictionary(forKey: orderedMetersKey) as? [String: [String]] ?? [:]
        self.ordersByScope = stored
    }

    /// Stable identity for one meter row.
    ///
    /// The rank has to survive a refresh, and `QuotaWindow.id` is a fresh
    /// `UUID` every time a provider is read, so the identity comes from the
    /// window itself rather than from its id.
    public nonisolated static func key(providerID: ProviderID, window: QuotaWindow) -> String {
        window.stableIdentity(for: providerID)
    }

    /// The same identity, scoped to an account. The primary account's key is
    /// unchanged; a secondary account's "Weekly" meter must not share a rank
    /// with the primary's.
    public nonisolated static func key(account: ProviderAccountKey, window: QuotaWindow) -> String {
        let base = window.stableIdentity(for: account.providerID)
        return account.isPrimary ? base : "\(account.rawValue)|\(base)"
    }

    /// A period-layout row's identity: `key(account:window:)`, which is the
    /// row's own id. `nil` for a provider's "no usage yet" row.
    public static func key(for row: QuotaPeriodRow) -> String? {
        guard let window = row.window else { return nil }
        return key(account: row.accountKey, window: window)
    }

    /// Scope for the "Standard" compact layout, where meters are grouped under
    /// their own provider and can only be reordered among their siblings.
    public nonisolated static func scopeForProvider(_ providerID: ProviderID) -> String {
        "provider:\(providerID.rawValue)"
    }

    /// The same scope for one account's block. The primary account's is the
    /// provider's, so orders saved before accounts existed still apply; each
    /// other account's block keeps an order of its own.
    public static func scopeForProvider(_ account: ProviderAccountKey) -> String {
        "provider:\(account.rawValue)"
    }

    /// Scope for the "Period" compact layout, where meters from every provider
    /// are grouped under their reset period instead.
    public nonisolated static func scopeForPeriod(_ group: QuotaPeriodGroup) -> String {
        "period:\(group.rawValue)"
    }

    /// The caller's natural order, rearranged by the ranks the user dragged in.
    ///
    /// Saved keys that are no longer on screen are ignored rather than
    /// resurrected, and keys that have never been seen are appended in their
    /// natural order. That second half is what keeps a meter a provider adds
    /// later — or one that only appears once a session is connected — from
    /// vanishing because it has no saved rank.
    ///
    /// Every natural item comes back exactly once. Builds before meter keys
    /// named the account saved some keys twice, one per account; placing
    /// items by position rather than by key keeps such a list from showing
    /// the first account's meter twice and hiding the second's.
    public func ordered<T>(_ natural: [T], scope: String, key: (T) -> String) -> [T] {
        let saved = ordersByScope[scope] ?? []
        guard !saved.isEmpty else { return natural }

        var unplacedPositions: [String: [Int]] = [:]
        for (index, item) in natural.enumerated() {
            unplacedPositions[key(item), default: []].append(index)
        }
        var placed = Set<Int>()
        var reordered: [T] = []
        for savedKey in saved {
            guard let index = unplacedPositions[savedKey]?.first else { continue }
            unplacedPositions[savedKey]?.removeFirst()
            placed.insert(index)
            reordered.append(natural[index])
        }
        reordered.append(contentsOf: natural.indices.filter { !placed.contains($0) }.map { natural[$0] })
        return reordered
    }

    /// Moves `key` next to `target` within `scope`, picking the side that
    /// matches the drag direction: dragged downwards it lands *after* the row
    /// it was dropped on, dragged upwards it lands *before* it.
    ///
    /// `natural` is the caller's *default* order — the meters it is showing
    /// before `ordered` rearranges them, not the rearranged result. Passing the
    /// displayed order instead would make every comparison below a tautology
    /// and pin ranks that were only ever relative to a previous drag.
    ///
    /// It also bounds the write: a stale saved rank for a meter that is no
    /// longer reported cannot be carried forward, and an unknown key or target
    /// is a no-op rather than an insertion at the end.
    public func move(_ key: String, toward target: String, scope: String, natural: [String]) {
        let natural = Self.uniqued(natural)
        guard key != target, natural.contains(key), natural.contains(target) else { return }

        let current = ordered(natural, scope: scope, key: { $0 })
        guard
            let sourceIndex = current.firstIndex(of: key),
            let targetIndex = current.firstIndex(of: target),
            let landingIndex = current.filter({ $0 != key }).firstIndex(of: target)
        else {
            return
        }
        move(key, toGap: sourceIndex < targetIndex ? landingIndex + 1 : landingIndex, scope: scope, natural: natural)
    }

    /// Moves `key` into the gap before the `gap`-th of the *other* meters as
    /// they show now, or after the last of them when `gap` is past the end.
    /// `natural` is the caller's default order, as for `move(_:toward:)`.
    public func move(_ key: String, toGap gap: Int, scope: String, natural: [String]) {
        // A repeated key could only ever save a list that hides a meter.
        let natural = Self.uniqued(natural)
        guard natural.contains(key) else { return }

        // Start from the default order with the user's ranks applied, so the
        // saved list never accumulates meters that have since disappeared.
        var updated = ordered(natural, scope: scope, key: { $0 })
        updated.removeAll { $0 == key }
        updated.insert(key, at: min(max(gap, 0), updated.count))

        guard updated != natural else {
            // The drag produced the default order, so there is nothing worth
            // storing — and pruning here keeps a scope that was merely
            // looked at from being written at all.
            if ordersByScope[scope] != nil {
                ordersByScope[scope] = nil
                save()
            }
            return
        }
        guard ordersByScope[scope] != updated else { return }
        ordersByScope[scope] = updated
        save()
    }

    private static func uniqued(_ keys: [String]) -> [String] {
        var seen = Set<String>()
        return keys.filter { seen.insert($0).inserted }
    }

    /// Restores the default order for one scope, leaving every other scope and
    /// the provider-card order alone.
    public func reset(scope: String) {
        guard ordersByScope.removeValue(forKey: scope) != nil else { return }
        save()
    }

    private func save() {
        // Drop the key entirely once every scope has been pruned, so a
        // dashboard the user has stopped rearranging leaves nothing behind.
        if ordersByScope.isEmpty {
            defaults.removeObject(forKey: orderedMetersKey)
        } else {
            defaults.set(ordersByScope, forKey: orderedMetersKey)
        }
    }
}

@MainActor
public final class ProviderCardDisclosureStore: ObservableObject {
    public static let shared = ProviderCardDisclosureStore()

    private let appGroupID = "group.com.chrisizatt.LLMUsageCounter"
    private let expandedStatePrefix = "providerCardTelemetryExpanded."

    private var defaults: UserDefaults {
        UserDefaults(suiteName: appGroupID) ?? .standard
    }

    private init() {}

    public func isExpanded(for providerID: ProviderID) -> Bool {
        let key = expandedStateKey(for: providerID)
        if defaults.object(forKey: key) == nil {
            return true
        }
        return defaults.bool(forKey: key)
    }

    public func setExpanded(_ expanded: Bool, for providerID: ProviderID) {
        defaults.set(expanded, forKey: expandedStateKey(for: providerID))
        objectWillChange.send()
    }

    public func toggle(_ providerID: ProviderID) {
        setExpanded(!isExpanded(for: providerID), for: providerID)
    }

    public func binding(for providerID: ProviderID) -> Binding<Bool> {
        Binding(
            get: { [weak self] in self?.isExpanded(for: providerID) ?? true },
            set: { [weak self] expanded in self?.setExpanded(expanded, for: providerID) }
        )
    }

    private func expandedStateKey(for providerID: ProviderID) -> String {
        "\(expandedStatePrefix)\(providerID.rawValue)"
    }
}

// MARK: - Provider Accounts

/// One additional account the user added under a provider. The primary account
/// is deliberately not a record: it needs no label, it always exists, and it is
/// what every install that predates accounts already has.
public struct ProviderAccountRecord: Codable, Hashable, Identifiable {
    public let providerID: ProviderID
    public let slot: String
    public var label: String
    public let createdAt: Date
    /// Insertion order within the provider. Timestamps lose sub-second
    /// precision on the way to disk, so two accounts added in the same second
    /// would otherwise swap places on the next launch.
    public let position: Int

    public init(providerID: ProviderID, slot: String, label: String, createdAt: Date = Date(), position: Int = 0) {
        self.providerID = providerID
        self.slot = ProviderAccountKey.normalizedSlot(slot)
        self.label = label
        self.createdAt = createdAt
        self.position = position
    }

    private enum CodingKeys: String, CodingKey {
        case providerID, slot, label, createdAt, position
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        providerID = try container.decode(ProviderID.self, forKey: .providerID)
        slot = ProviderAccountKey.normalizedSlot(try container.decode(String.self, forKey: .slot))
        label = try container.decode(String.self, forKey: .label)
        createdAt = try container.decodeIfPresent(Date.self, forKey: .createdAt) ?? Date()
        position = try container.decodeIfPresent(Int.self, forKey: .position) ?? 0
    }

    public var key: ProviderAccountKey {
        ProviderAccountKey(providerID: providerID, slot: slot)
    }

    public var id: String { key.rawValue }
}

/// The accounts each provider tracks beyond its primary one, with the labels
/// the user gave them. Lives in the App Group so the widget can label rows too.
@MainActor
public final class ProviderAccountRegistry: ObservableObject {
    public static let shared = ProviderAccountRegistry()

    private nonisolated static let appGroupID = "group.com.chrisizatt.LLMUsageCounter"
    private nonisolated static let recordsKey = "providerAccountRecords.v1"
    private nonisolated static let maxAccountsPerProvider = 8

    @Published public private(set) var records: [ProviderAccountRecord]

    private let defaultsOverride: UserDefaults?

    private var defaults: UserDefaults {
        if let defaultsOverride { return defaultsOverride }
        return UserDefaults(suiteName: Self.appGroupID) ?? .standard
    }

    public convenience init(defaults: UserDefaults) {
        self.init(defaultsProvider: defaults)
    }

    private init(defaultsProvider: UserDefaults? = nil) {
        self.defaultsOverride = defaultsProvider
        self.records = Self.load(from: defaultsProvider ?? (UserDefaults(suiteName: Self.appGroupID) ?? .standard))
    }

    // MARK: Reading

    /// Secondary accounts of one provider, oldest first.
    public func accounts(for providerID: ProviderID) -> [ProviderAccountRecord] {
        Self.accounts(for: providerID, in: records)
    }

    /// Every account key the coordinator should refresh for a provider: the
    /// primary, then the secondaries in the order they were added.
    public func keys(for providerID: ProviderID) -> [ProviderAccountKey] {
        [.primary(providerID)] + accounts(for: providerID).map(\.key)
    }

    public func record(for key: ProviderAccountKey) -> ProviderAccountRecord? {
        records.first { $0.key == key }
    }

    public func label(for key: ProviderAccountKey) -> String? {
        record(for: key)?.label
    }

    public func canAddAccount(for providerID: ProviderID) -> Bool {
        providerID.supportsAdditionalAccounts
            && accounts(for: providerID).count < Self.maxAccountsPerProvider
    }

    // MARK: Writing

    /// iOS mirrors only the account roster and labels, never Mac credentials.
    /// The caller supplies the merged cache so failed providers keep their rows.
    public func reconcileSyncedAccounts(from snapshots: [QuotaSnapshot]) {
        let existing = Dictionary(records.map { ($0.key, $0) }, uniquingKeysWith: { first, _ in first })
        var positions: [ProviderID: Int] = [:]
        var seen = Set<ProviderAccountKey>()
        let synced: [ProviderAccountRecord] = snapshots.compactMap { snapshot in
            guard !snapshot.isPrimaryAccount, snapshot.providerID.supportsAdditionalAccounts,
                  seen.insert(snapshot.accountKey).inserted else { return nil }
            positions[snapshot.providerID, default: 0] += 1
            return ProviderAccountRecord(
                providerID: snapshot.providerID, slot: snapshot.accountSlot,
                label: snapshot.accountLabel ?? existing[snapshot.accountKey]?.label ?? "Account \(positions[snapshot.providerID]! + 1)",
                createdAt: existing[snapshot.accountKey]?.createdAt ?? snapshot.fetchedAt,
                position: positions[snapshot.providerID]!
            )
        }
        guard synced != records else { return }
        records = synced
        save()
    }

    /// Adds a secondary account and returns it. A blank label gets a numbered
    /// default so the card never shows an empty chip.
    @discardableResult
    public func addAccount(for providerID: ProviderID, label: String) -> ProviderAccountRecord? {
        guard canAddAccount(for: providerID) else { return nil }
        var slot = ProviderAccountKey.makeSlot()
        while records.contains(where: { $0.providerID == providerID && $0.slot == slot }) {
            slot = ProviderAccountKey.makeSlot()
        }
        let siblings = accounts(for: providerID)
        let resolvedLabel = Self.resolvedLabel(label, existingCount: siblings.count)
        let position = (siblings.map(\.position).max() ?? 0) + 1
        let record = ProviderAccountRecord(providerID: providerID, slot: slot, label: resolvedLabel, position: position)
        records.append(record)
        save()
        return record
    }

    public func rename(_ key: ProviderAccountKey, to label: String) {
        guard let index = records.firstIndex(where: { $0.key == key }) else { return }
        let resolved = Self.resolvedLabel(label, existingCount: max(0, accounts(for: key.providerID).count - 1))
        guard records[index].label != resolved else { return }
        records[index].label = resolved
        save()
    }

    /// Forgets the account's label and slot. Its credential and snapshot are
    /// the caller's to remove; the registry only owns the roster.
    public func remove(_ key: ProviderAccountKey) {
        let before = records.count
        records.removeAll { $0.key == key }
        guard records.count != before else { return }
        save()
    }

    // MARK: Nonisolated readers (widget, coordinator ordering)

    public nonisolated static func nonisolatedRecords() -> [ProviderAccountRecord] {
        load(from: UserDefaults(suiteName: appGroupID) ?? .standard)
    }

    public nonisolated static func nonisolatedLabel(for key: ProviderAccountKey) -> String? {
        guard !key.isPrimary else { return nil }
        return nonisolatedRecords().first { $0.key == key }?.label
    }

    /// 0 for the primary account, then creation order. Sorting by provider
    /// rank and then this keeps a provider's accounts together, primary on top.
    public nonisolated static func nonisolatedRank(for key: ProviderAccountKey) -> Int {
        rank(for: key, in: nonisolatedRecords())
    }

    public nonisolated static func rank(for key: ProviderAccountKey, in records: [ProviderAccountRecord]) -> Int {
        guard !key.isPrimary else { return 0 }
        let siblings = accounts(for: key.providerID, in: records)
        guard let index = siblings.firstIndex(where: { $0.key == key }) else { return Int.max }
        return index + 1
    }

    // MARK: Private

    private nonisolated static func accounts(
        for providerID: ProviderID,
        in records: [ProviderAccountRecord]
    ) -> [ProviderAccountRecord] {
        records
            .filter { $0.providerID == providerID }
            .sorted { lhs, rhs in
                if lhs.position != rhs.position { return lhs.position < rhs.position }
                if lhs.createdAt != rhs.createdAt { return lhs.createdAt < rhs.createdAt }
                return lhs.slot < rhs.slot
            }
    }

    private nonisolated static func resolvedLabel(_ label: String, existingCount: Int) -> String {
        let trimmed = label.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? "Account \(existingCount + 2)" : String(trimmed.prefix(40))
    }

    private nonisolated static func load(from defaults: UserDefaults) -> [ProviderAccountRecord] {
        guard let data = defaults.data(forKey: recordsKey) else { return [] }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let decoded = (try? decoder.decode([ProviderAccountRecord].self, from: data)) ?? []
        // A record whose provider no longer supports accounts, or whose slot
        // is empty, cannot be addressed and is dropped rather than shown.
        return decoded.filter { $0.providerID.supportsAdditionalAccounts && !$0.slot.isEmpty }
    }

    private func save() {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        if records.isEmpty {
            defaults.removeObject(forKey: Self.recordsKey)
        } else if let data = try? encoder.encode(records) {
            defaults.set(data, forKey: Self.recordsKey)
        }
        WidgetCenter.shared.reloadAllTimelines()
        objectWillChange.send()
    }
}
