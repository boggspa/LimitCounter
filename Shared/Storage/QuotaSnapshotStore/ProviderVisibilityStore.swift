import Foundation
import WidgetKit
import SwiftUI
import Combine

/// Reads and writes normalized QuotaSnapshot data to the shared App Group container.
/// Both the main app and widget extension use this class.
/// No credentials or raw API responses are ever stored here.

// MARK: - ProviderVisibilityStore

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

