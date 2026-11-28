import Foundation
import WidgetKit
import SwiftUI
import Combine

/// Reads and writes normalized QuotaSnapshot data to the shared App Group container.
/// Both the main app and widget extension use this class.
/// No credentials or raw API responses are ever stored here.

// MARK: - PinnedPanelKind

public enum PinnedPanelKind: String, Codable, CaseIterable, Hashable {
    case overview
    case provider
}


// MARK: - PinnedPanelState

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


// MARK: - PinnedPanelStore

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

