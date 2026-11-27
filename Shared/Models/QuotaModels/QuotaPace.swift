import CryptoKit
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Quota Pace

public enum QuotaPaceState: String, Codable, Hashable {
    case ahead
    case onTrack
    case behind

    public var title: String {
        switch self {
        case .ahead:
            return "Ahead"
        case .onTrack:
            return "On track"
        case .behind:
            return "Behind"
        }
    }
}

public struct QuotaPace: Codable, Equatable, Hashable {
    public let expectedFraction: Double
    public let actualFraction: Double
    public let deltaFraction: Double
    public let state: QuotaPaceState

    public var shouldSurface: Bool {
        true
    }

    public var compactStatusText: String {
        let value = max(1, Int((abs(deltaFraction) * 100).rounded()))
        return "\(state.title) \(value)%"
    }

    public var colorHex: String {
        switch state {
        case .ahead:
            return "#22C55E"
        case .onTrack:
            return "#3B82F6"
        case .behind:
            return "#F97316"
        }
    }
}

