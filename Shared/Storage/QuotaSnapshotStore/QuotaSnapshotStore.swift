import Foundation
import WidgetKit
import SwiftUI
import Combine

/// Reads and writes normalized QuotaSnapshot data to the shared App Group container.
/// Both the main app and widget extension use this class.
/// No credentials or raw API responses are ever stored here.
// MARK: - QuotaSnapshotStore
public final class QuotaSnapshotStore {

    public static let shared = QuotaSnapshotStore()

    private let appGroupID = "group.com.chrisizatt.LLMUsageCounter"
    private let snapshotsKey = "cachedQuotaSnapshots"
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let defaultsOverride: UserDefaults?

    /// One snapshot as last written: its JSON, and the snapshot that JSON
    /// decodes back to (dates lose their fractional seconds on the way).
    private struct EncodedSnapshot {
        let json: Data
        let stored: QuotaSnapshot
    }

    /// A sync upserts each provider in turn, and every upsert used to decode
    /// and re-encode every provider's snapshot. The stored bytes and what
    /// they decode to are remembered, so a load decodes nothing while those
    /// bytes are unchanged, and a save encodes only the snapshots that differ
    /// from their last-written JSON. Both are checked against the stored
    /// bytes, so a write by the widget or another store is always picked up.
    private let memoLock = NSLock()
    private var loaded: (data: Data, snapshots: [QuotaSnapshot])?
    private var encodedByAccount: [ProviderAccountKey: EncodedSnapshot] = [:]

    private var defaults: UserDefaults {
        if let defaultsOverride { return defaultsOverride }
        return UserDefaults(suiteName: appGroupID) ?? .standard
    }

    public init(defaults: UserDefaults? = nil) {
        defaultsOverride = defaults
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
    }

    // MARK: - Read

    public func loadSnapshots() -> [QuotaSnapshot] {
        guard let data = defaults.data(forKey: snapshotsKey) else {
            return []
        }
        memoLock.lock()
        let remembered = loaded
        memoLock.unlock()
        if let remembered, remembered.data == data {
            return remembered.snapshots
        }

        guard let snapshots = try? decoder.decode([QuotaSnapshot].self, from: data) else {
            return []
        }
        let cleaned = snapshots.map { CodexActivityHistory.cleaned($0) }
        if cleaned != snapshots {
            save(cleaned)
        } else {
            memoLock.lock()
            loaded = (data, cleaned)
            memoLock.unlock()
        }
        return cleaned
    }

    /// The provider's primary account. Callers that never asked about accounts
    /// keep getting what they always got; a provider with only secondary
    /// accounts stored (not a state the coordinator produces) yields the first.
    public func snapshot(for providerID: ProviderID) -> QuotaSnapshot? {
        let matching = loadSnapshots().filter { $0.providerID == providerID }
        return matching.first { $0.isPrimaryAccount } ?? matching.first
    }

    public func snapshot(for account: ProviderAccountKey) -> QuotaSnapshot? {
        loadSnapshots().first { $0.accountKey == account }
    }

    /// Every stored account of one provider, primary first, then in the order
    /// the accounts were added.
    public func snapshots(for providerID: ProviderID) -> [QuotaSnapshot] {
        loadSnapshots()
            .filter { $0.providerID == providerID }
            .sorted { ProviderAccountRegistry.nonisolatedRank(for: $0.accountKey) < ProviderAccountRegistry.nonisolatedRank(for: $1.accountKey) }
    }

    // MARK: - Write

    /// Upserts a single account snapshot, preserving every other account and
    /// provider. Call WidgetCenter.shared.reloadAllTimelines() after this from
    /// the main app.
    public func upsert(_ snapshot: QuotaSnapshot) {
        var current = loadSnapshots()
        current.removeAll { $0.accountKey == snapshot.accountKey }
        current.append(snapshot)
        save(current)
    }

    /// Replaces all snapshots atomically.
    public func replaceAll(_ snapshots: [QuotaSnapshot]) {
        save(snapshots)
    }

    // MARK: - Clear

    /// Removes every account of the provider.
    public func clear(providerID: ProviderID) {
        var current = loadSnapshots()
        current.removeAll { $0.providerID == providerID }
        save(current)
    }

    public func clear(account: ProviderAccountKey) {
        var current = loadSnapshots()
        current.removeAll { $0.accountKey == account }
        save(current)
    }

    public func clearAll() {
        defaults.removeObject(forKey: snapshotsKey)
        memoLock.lock()
        loaded = nil
        encodedByAccount = [:]
        memoLock.unlock()
    }

    // MARK: - Staleness

    /// Returns true if the stored snapshot is older than `threshold` seconds.
    public func isStale(providerID: ProviderID, threshold: TimeInterval = 3600) -> Bool {
        guard let snap = snapshot(for: providerID) else { return true }
        return Date().timeIntervalSince(snap.fetchedAt) > threshold
    }

    // MARK: - Private

    private func save(_ snapshots: [QuotaSnapshot]) {
        // Apply this on writes too, so an older synced snapshot cannot restore
        // diagnostic markers that were already removed from local history.
        let cleaned = snapshots.map { CodexActivityHistory.cleaned($0) }
        memoLock.lock()
        let previous = encodedByAccount
        memoLock.unlock()

        // The array's JSON is its elements' JSON joined, so an unchanged
        // snapshot's last-written JSON is reused as it stands.
        var written: [ProviderAccountKey: EncodedSnapshot] = [:]
        var stored: [QuotaSnapshot] = []
        stored.reserveCapacity(cleaned.count)
        var data = Data("[".utf8)
        for snapshot in cleaned {
            let encoded: EncodedSnapshot
            if let last = previous[snapshot.accountKey], last.stored == snapshot {
                encoded = last
            } else {
                guard let json = try? encoder.encode(snapshot),
                      let roundTripped = try? decoder.decode(QuotaSnapshot.self, from: json) else {
                    return
                }
                encoded = EncodedSnapshot(json: json, stored: roundTripped)
            }
            if !stored.isEmpty {
                data.append(UInt8(ascii: ","))
            }
            data.append(encoded.json)
            stored.append(encoded.stored)
            written[snapshot.accountKey] = encoded
        }
        data.append(UInt8(ascii: "]"))

        defaults.set(data, forKey: snapshotsKey)
        memoLock.lock()
        loaded = (data, stored)
        encodedByAccount = written
        memoLock.unlock()
    }
}

public enum UsageRefreshCadence {
    public static let appGroupID = "group.com.chrisizatt.LLMUsageCounter"
    public static let requestedRefreshIntervalMinutesKey = "requestedRefreshIntervalMinutes"
    public static let allowedIntervalMinutes = [1, 2, 3, 5, 10, 15, 30]
    public static let defaultIntervalMinutes = 15

    private static var defaults: UserDefaults {
        UserDefaults(suiteName: appGroupID) ?? .standard
    }

    public static var requestedRefreshIntervalMinutes: Int {
        let stored = defaults.integer(forKey: requestedRefreshIntervalMinutesKey)
        guard allowedIntervalMinutes.contains(stored) else {
            return defaultIntervalMinutes
        }
        return stored
    }

    public static var requestedRefreshInterval: TimeInterval {
        TimeInterval(requestedRefreshIntervalMinutes * 60)
    }

    public static func setRequestedRefreshIntervalMinutes(_ minutes: Int) {
        let normalized = allowedIntervalMinutes.contains(minutes) ? minutes : defaultIntervalMinutes
        defaults.set(normalized, forKey: requestedRefreshIntervalMinutesKey)
    }

    public static func intervalLabel(for minutes: Int) -> String {
        minutes == 1 ? "1 minute" : "\(minutes) minutes"
    }
}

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

public enum PinnedPanelKind: String, Codable, CaseIterable, Hashable {
    case overview
    case provider
}

public struct PinnedPanelState: Codable, Identifiable, Equatable, Hashable {
    public var kind: PinnedPanelKind
    public var providerID: ProviderID?
    public var isVisible: Bool
    public var frameAutosaveName: String
    public var selectedOverviewProviderIDs: [ProviderID]

    public var id: String {
        switch kind {
        case .overview:
            return "overview"
        case .provider:
            return "provider.\(providerID?.rawValue ?? "unknown")"
        }
    }

    public init(
        kind: PinnedPanelKind,
        providerID: ProviderID? = nil,
        isVisible: Bool = false,
        frameAutosaveName: String? = nil,
        selectedOverviewProviderIDs: [ProviderID] = []
    ) {
        self.kind = kind
        self.providerID = providerID
        self.isVisible = isVisible
        self.frameAutosaveName = frameAutosaveName ?? Self.defaultFrameAutosaveName(kind: kind, providerID: providerID)
        self.selectedOverviewProviderIDs = selectedOverviewProviderIDs
    }

    public static func overviewDefault(visibleProviderIDs: [ProviderID] = Array(ProviderID.userFacingCases.prefix(4))) -> PinnedPanelState {
        PinnedPanelState(
            kind: .overview,
            isVisible: false,
            frameAutosaveName: defaultFrameAutosaveName(kind: .overview, providerID: nil),
            selectedOverviewProviderIDs: Array(visibleProviderIDs.prefix(4))
        )
    }

    public static func providerDefault(_ providerID: ProviderID) -> PinnedPanelState {
        PinnedPanelState(
            kind: .provider,
            providerID: providerID,
            isVisible: false,
            frameAutosaveName: defaultFrameAutosaveName(kind: .provider, providerID: providerID)
        )
    }

    public static func defaultFrameAutosaveName(kind: PinnedPanelKind, providerID: ProviderID?) -> String {
        switch kind {
        case .overview:
            return "PinnedPanel.overview"
        case .provider:
            return "PinnedPanel.provider.\(providerID?.rawValue ?? "unknown")"
        }
    }
}

@MainActor
public final class PinnedPanelStore: ObservableObject {
    public static let shared = PinnedPanelStore()

    private let appGroupID = "group.com.chrisizatt.LLMUsageCounter"
    private let panelsKey = "pinnedPanelStates"
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private let defaultsOverride: UserDefaults?

    @Published private var states: [PinnedPanelState]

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
        if let data = resolvedDefaults.data(forKey: panelsKey),
           let decoded = try? decoder.decode([PinnedPanelState].self, from: data) {
            self.states = Self.normalizedStates(decoded)
        } else {
            self.states = Self.defaultStates()
        }
    }

    public var allStates: [PinnedPanelState] {
        states
    }

    public var visibleStates: [PinnedPanelState] {
        states.filter(\.isVisible)
    }

    public func state(kind: PinnedPanelKind, providerID: ProviderID? = nil) -> PinnedPanelState {
        let id = PinnedPanelState(kind: kind, providerID: providerID).id
        return states.first(where: { $0.id == id }) ?? Self.defaultState(kind: kind, providerID: providerID)
    }

    public func isVisible(kind: PinnedPanelKind, providerID: ProviderID? = nil) -> Bool {
        state(kind: kind, providerID: providerID).isVisible
    }

    @discardableResult
    public func setVisible(_ visible: Bool, kind: PinnedPanelKind, providerID: ProviderID? = nil) -> PinnedPanelState {
        var updated = state(kind: kind, providerID: providerID)
        updated.isVisible = visible
        upsert(updated)
        return updated
    }

    @discardableResult
    public func toggle(kind: PinnedPanelKind, providerID: ProviderID? = nil) -> PinnedPanelState {
        let current = state(kind: kind, providerID: providerID)
        return setVisible(!current.isVisible, kind: kind, providerID: providerID)
    }

    public func updateOverviewProviders(_ providerIDs: [ProviderID]) {
        var overview = state(kind: .overview)
        overview.selectedOverviewProviderIDs = Array(providerIDs.filter(\.isUserFacingInProviderLists).prefix(4))
        upsert(overview)
    }

    public func reset() {
        states = Self.defaultStates()
        save()
    }

    public static func normalizedStates(_ decoded: [PinnedPanelState]) -> [PinnedPanelState] {
        var output = defaultStates()

        for state in decoded {
            guard state.kind == .overview || state.providerID?.isUserFacingInProviderLists == true else {
                continue
            }

            let normalized = PinnedPanelState(
                kind: state.kind,
                providerID: state.providerID,
                isVisible: state.isVisible,
                frameAutosaveName: state.frameAutosaveName.isEmpty
                    ? PinnedPanelState.defaultFrameAutosaveName(kind: state.kind, providerID: state.providerID)
                    : state.frameAutosaveName,
                selectedOverviewProviderIDs: state.selectedOverviewProviderIDs.filter(\.isUserFacingInProviderLists)
            )

            output.removeAll { $0.id == normalized.id }
            output.append(normalized)
        }

        return output.sorted { lhs, rhs in
            let lhsRank = lhs.kind == .overview ? -1 : ProviderCardOrderStore.nonisolatedRank(for: lhs.providerID ?? .openai)
            let rhsRank = rhs.kind == .overview ? -1 : ProviderCardOrderStore.nonisolatedRank(for: rhs.providerID ?? .openai)
            return lhsRank < rhsRank
        }
    }

    private static func defaultStates() -> [PinnedPanelState] {
        [PinnedPanelState.overviewDefault()] + ProviderID.userFacingCases.map(PinnedPanelState.providerDefault)
    }

    private static func defaultState(kind: PinnedPanelKind, providerID: ProviderID?) -> PinnedPanelState {
        switch kind {
        case .overview:
            return .overviewDefault()
        case .provider:
            return .providerDefault(providerID ?? .openai)
        }
    }

    private func upsert(_ state: PinnedPanelState) {
        states.removeAll { $0.id == state.id }
        states.append(state)
        states = Self.normalizedStates(states)
        save()
        objectWillChange.send()
    }

    private func save() {
        guard let data = try? encoder.encode(states) else { return }
        defaults.set(data, forKey: panelsKey)
    }
}

@MainActor
public final class ProviderVisibilityStore: ObservableObject {
    public static let shared = ProviderVisibilityStore()

    private let appGroupID = "group.com.chrisizatt.LLMUsageCounter"
    private let hiddenProvidersKey = "hiddenProviderIDs"

    @Published private var hiddenProviderIDs: Set<ProviderID>

    private var defaults: UserDefaults {
        UserDefaults(suiteName: appGroupID) ?? .standard
    }

    private init() {
        let appGroupID = "group.com.chrisizatt.LLMUsageCounter"
        let defaults = UserDefaults(suiteName: appGroupID) ?? .standard
        let stored = defaults.array(forKey: hiddenProvidersKey) as? [String] ?? []
        self.hiddenProviderIDs = Set(stored.compactMap(ProviderID.init(rawValue:)))
    }

    public func isVisible(_ providerID: ProviderID) -> Bool {
        !hiddenProviderIDs.contains(providerID)
    }

    public func setVisible(_ providerID: ProviderID, _ visible: Bool) {
        if visible {
            hiddenProviderIDs.remove(providerID)
        } else {
            hiddenProviderIDs.insert(providerID)
        }
        save()
        WidgetCenter.shared.reloadAllTimelines()
    }

    public func toggle(_ providerID: ProviderID) {
        setVisible(providerID, !isVisible(providerID))
    }

    public var allVisibleProviderIDs: [ProviderID] {
        ProviderID.userFacingCases.filter { !hiddenProviderIDs.contains($0) }
    }

    public func binding(for providerID: ProviderID) -> Binding<Bool> {
        Binding(
            get: { [weak self] in self?.isVisible(providerID) ?? true },
            set: { [weak self] visible in self?.setVisible(providerID, visible) }
        )
    }

    private func save() {
        let values = ProviderID.allCases.filter { hiddenProviderIDs.contains($0) }.map(\.rawValue)
        defaults.set(values, forKey: hiddenProvidersKey)
        objectWillChange.send()
    }
}

/// Persists the user's preferred dashboard layout — the standard
/// per-provider card list, or the compact stacked-meters view.
/// Mirrors `ProviderVisibilityStore`'s storage pattern so the setting
/// flows through the App Group container and is visible to widgets if
/// they ever need to react to it.
public enum DashboardLayoutMode: String, Codable, CaseIterable {
    /// Compact off — the standard per-provider card list.
    case standard
    /// Compact, meters grouped under their provider (the original
    /// compact layout).
    case compact
    /// Compact, meters regrouped under their reset period (5H, Daily,
    /// Weekly, Monthly + API) with providers interleaved.
    case compactPeriod

    /// True for every mode that folds the per-provider cards into the
    /// single stacked-meter card.
    public var isCompact: Bool { self != .standard }

    /// Titles/subtitles/icons for the dashboard's compact-style picker.
    public var pickerTitle: String {
        switch self {
        case .standard: return "Off"
        case .compact: return "Standard"
        case .compactPeriod: return "Period"
        }
    }

    public var pickerSubtitle: String {
        switch self {
        case .standard: return "Full provider cards"
        case .compact: return "Meters grouped by provider"
        case .compactPeriod: return "Meters grouped by reset period"
        }
    }

    public var pickerIconName: String {
        switch self {
        case .standard: return "rectangle.expand.vertical"
        case .compact: return "rectangle.compress.vertical"
        case .compactPeriod: return "clock.arrow.circlepath"
        }
    }
}

public final class DashboardLayoutModeStore: ObservableObject {
    public static let shared = DashboardLayoutModeStore()

    private let appGroupID = "group.com.chrisizatt.LLMUsageCounter"
    private let modeKey = "dashboardLayoutMode"

    @Published public private(set) var mode: DashboardLayoutMode

    private var defaults: UserDefaults {
        UserDefaults(suiteName: appGroupID) ?? .standard
    }

    private init() {
        let stored = (UserDefaults(suiteName: appGroupID) ?? .standard).string(forKey: modeKey)
        self.mode = stored.flatMap(DashboardLayoutMode.init(rawValue:)) ?? .standard
    }

    public func setMode(_ newMode: DashboardLayoutMode) {
        guard newMode != mode else { return }
        mode = newMode
        defaults.set(newMode.rawValue, forKey: modeKey)
    }

    /// Flips between "compact off" and the last compact style the user
    /// picked — kept so callers that only want an on/off switch (menu
    /// bar, keyboard shortcuts) don't have to know about the styles.
    public func toggle() {
        setMode(mode.isCompact ? .standard : .compact)
    }
}
