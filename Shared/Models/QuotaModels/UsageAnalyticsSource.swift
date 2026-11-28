import CryptoKit
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif


// MARK: - UsageAnalyticsSource

public enum UsageAnalyticsSource: String, Codable, Hashable {
    case officialAPI
    case localEstimate
    case localTelemetry
    case manualAnchor
}

