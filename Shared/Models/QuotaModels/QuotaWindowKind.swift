import CryptoKit
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Quota Window Kind

public enum QuotaWindowKind: String, Codable, Hashable {
    case session
    case daily
    case weekly
    case monthly
    case yearly
    case sliding
    case project
    case custom
}

