import CryptoKit
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Snapshot

public enum ProviderFetchState: String, Codable, Hashable {
    case success
    case error
    case notConfigured

    public nonisolated var isHealthy: Bool {
        self == .success
    }
}

