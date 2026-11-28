import CryptoKit
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif


// MARK: - ProviderIntegrationStatus

public enum ProviderIntegrationStatus: String, Codable, Hashable {
    case prototype
    case session
    case enterprise

    public var badgeTitle: String {
        switch self {
        case .prototype: return "Prototype"
        case .session:   return "Local Session"
        case .enterprise: return "Enterprise"
        }
    }
}

