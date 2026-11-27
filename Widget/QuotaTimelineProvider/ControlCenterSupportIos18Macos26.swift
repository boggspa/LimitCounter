import WidgetKit
import SwiftUI
import AppIntents

// MARK: - Control Center Support (iOS 18+ / macOS 26+)

// ControlWidget, ControlWidgetConfiguration, StaticControlConfiguration,
// ControlWidgetButton and ControlCenter are all `@available(iOS 18.0,
// macOS 26.0, *)` — Control Center did not reach the Mac until 26. These four
// guards used to say `macOS 15.0`, copying the iOS number across, which read as
// correct only because a 26.0 deployment target makes every macOS-26 symbol
// unconditionally available and so stops the compiler checking. Lower the floor
// and the annotation is what stands between this file and nineteen errors, and
// at runtime a weak-imported symbol binds to NULL rather than failing to link —
// so the number has to be the real one.

@available(iOS 18.0, macOS 26.0, *)
public struct AIUsageControl: ControlWidget {
    public static let kind = "AIUsageControl"

    public init() {}

    public var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: OpenAppIntent()) {
                Label("Limit Counter", systemImage: "chart.bar.fill")
            }
            .tint(ProGlassTheme.accent)
        }
        .displayName("Limit Counter")
        .description("Quickly open Limit Counter to check quotas.")
    }
}

@available(iOS 18.0, macOS 26.0, *)
public struct AIUsageRefreshControl: ControlWidget {
    public static let kind = "AIUsageRefreshControl"

    public init() {}

    public var body: some ControlWidgetConfiguration {
        StaticControlConfiguration(kind: Self.kind) {
            ControlWidgetButton(action: RefreshAIUsageIntent()) {
                Label("Refresh Usage", systemImage: "arrow.clockwise")
            }
            .tint(ProGlassTheme.accent)
        }
        .displayName("Refresh Limit Counter")
        .description("Refresh cached Limit Counter snapshots for widgets and controls.")
    }
}

public struct OpenAppIntent: ControlConfigurationIntent {
    public static let title: LocalizedStringResource = "Open Limit Counter"
    public static let isDiscoverable = true
    public static let opensApp = true
    @available(iOS 26.0, macOS 26.0, *)
    public static let supportedModes: IntentModes = [.foreground(.immediate)]

    public init() {}

    public func perform() async throws -> some IntentResult {
        .result()
    }
}

public struct RefreshAIUsageIntent: AppIntent {
    public static let title: LocalizedStringResource = "Refresh Limit Counter"
    public static let description = IntentDescription("Reloads widgets and controls from the shared Limit Counter cache.")
    public static let isDiscoverable = true
    public static let openAppWhenRun = false
    @available(iOS 26.0, macOS 26.0, *)
    public static let supportedModes: IntentModes = [.background]

    public init() {}

    public func perform() async throws -> some IntentResult {
        WidgetCenter.shared.reloadAllTimelines()
        if #available(iOS 18.0, macOS 26.0, *) {
            ControlCenter.shared.reloadAllControls()
        }
        return .result(dialog: "Limit Counter refreshed")
    }
}

