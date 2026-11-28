import CryptoKit
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif


// MARK: - AppIconCandidate

public struct AppIconCandidate {
    let bundleIdentifier: String
    let applicationNames: [String]
}

