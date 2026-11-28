import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif

// MARK: - Muse Code subscription CLI metering (`muse` → /usage)

/// The Muse Code subscription meters as reported by the local CLI. The CLI
/// talks to Meta's own API with the user's OAuth session, so unlike the
/// console scrape it carries no anti-abuse risk and can be polled far more
/// often. It also reports a reset for the rolling *current* window, which the
/// console page does not expose.
public struct MuseCliSubscriptionReading: Sendable, Equatable, Codable {
    public let planName: String?
    public let currentUsedPercent: Double?
    public let currentResetAt: Date?
    public let weeklyUsedPercent: Double?
    public let weeklyResetAt: Date?

    public init(
        planName: String?,
        currentUsedPercent: Double?,
        currentResetAt: Date?,
        weeklyUsedPercent: Double?,
        weeklyResetAt: Date?
    ) {
        self.planName = planName
        self.currentUsedPercent = currentUsedPercent
        self.currentResetAt = currentResetAt
        self.weeklyUsedPercent = weeklyUsedPercent
        self.weeklyResetAt = weeklyResetAt
    }

    public var isEmpty: Bool {
        currentUsedPercent == nil && weeklyUsedPercent == nil
    }
}






