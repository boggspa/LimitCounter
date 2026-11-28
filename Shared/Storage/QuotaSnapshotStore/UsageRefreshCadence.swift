import Foundation
import WidgetKit
import SwiftUI
import Combine

/// Reads and writes normalized QuotaSnapshot data to the shared App Group container.
/// Both the main app and widget extension use this class.
/// No credentials or raw API responses are ever stored here.

// MARK: - UsageRefreshCadence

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

