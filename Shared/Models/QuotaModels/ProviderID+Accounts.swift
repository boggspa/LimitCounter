import CryptoKit
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif


// MARK: - ProviderID

public extension ProviderID {
    /// Whether more than one account of this provider can be tracked side by
    /// side. A local desktop cache (ChatGPT) is one install, one account; the
    /// telemetry and heatmap pseudo-providers are not accounts at all.
    var supportsAdditionalAccounts: Bool {
        switch self {
        case .chatgpt, .codexTelemetry, .heatmap:
            return false
        default:
            return isUserFacingInProviderLists
        }
    }
}

