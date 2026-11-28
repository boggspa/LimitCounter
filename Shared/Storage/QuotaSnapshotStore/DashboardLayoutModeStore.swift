import Foundation
import WidgetKit
import SwiftUI
import Combine

/// Reads and writes normalized QuotaSnapshot data to the shared App Group container.
/// Both the main app and widget extension use this class.
/// No credentials or raw API responses are ever stored here.

// MARK: - DashboardLayoutMode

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


// MARK: - DashboardLayoutModeStore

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

