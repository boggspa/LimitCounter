import CryptoKit
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif


#if os(macOS)
// MARK: - AppIconCandidate

public struct AppIconCandidate {
    let bundleIdentifier: String
    let applicationNames: [String]
}
#endif
