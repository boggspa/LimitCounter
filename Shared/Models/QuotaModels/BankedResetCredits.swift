import CryptoKit
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Banked Reset Credits

/// A provider-issued usage-limit reset the user can redeem ("banked").
public struct QuotaResetCredit: Codable, Identifiable, Equatable, Hashable {
    public let id: String
    public let status: String?
    public let grantedAt: Date?
    public let expiresAt: Date?
    public let title: String?
    public let note: String?

    public init(
        id: String,
        status: String? = nil,
        grantedAt: Date? = nil,
        expiresAt: Date? = nil,
        title: String? = nil,
        note: String? = nil
    ) {
        self.id = id
        self.status = status
        self.grantedAt = grantedAt
        self.expiresAt = expiresAt
        self.title = title
        self.note = note
    }

    public var isAvailable: Bool {
        guard let status = status?.lowercased() else { return true }
        return status == "available" || status == "active" || status == "redeemable"
    }
}

public enum QuotaResetCreditEventKind: String, Codable, Hashable {
    case granted
    case used
    case expired
}

/// One entry of a provider's own reset-credit history ("Reset received",
/// "Reset used").
public struct QuotaResetCreditEvent: Codable, Identifiable, Equatable, Hashable {
    public let id: String
    public let kind: QuotaResetCreditEventKind
    public let occurredAt: Date

    public init(id: String, kind: QuotaResetCreditEventKind, occurredAt: Date) {
        self.id = id
        self.kind = kind
        self.occurredAt = occurredAt
    }
}

/// Provider-reported state of banked usage-limit resets. Codex reports this
/// directly; Qwen's console shows the available count on its plan page.
public struct QuotaResetCreditSummary: Codable, Equatable, Hashable {
    public let availableCount: Int
    public let earnedCount: Int?
    public let credits: [QuotaResetCredit]
    public let history: [QuotaResetCreditEvent]
    public let redeemHint: String?
    public let observedAt: Date

    public init(
        availableCount: Int,
        earnedCount: Int? = nil,
        credits: [QuotaResetCredit] = [],
        history: [QuotaResetCreditEvent] = [],
        redeemHint: String? = nil,
        observedAt: Date = Date()
    ) {
        self.availableCount = max(0, availableCount)
        self.earnedCount = earnedCount
        self.credits = credits
        self.history = history
        self.redeemHint = redeemHint
        self.observedAt = observedAt
    }

    /// Soonest expiry among the credits that can still be redeemed.
    public var nearestExpiry: Date? {
        credits.filter(\.isAvailable).compactMap(\.expiresAt).min()
    }

    public var hasAvailableReset: Bool {
        availableCount > 0
    }

    /// "1 reset banked · expires in 2h".
    public func statusLine(at now: Date = Date()) -> String? {
        guard availableCount > 0 else { return nil }
        let count = availableCount == 1 ? "1 reset banked" : "\(availableCount) resets banked"
        guard let expiry = nearestExpiry else { return count }
        let remaining = expiry.timeIntervalSince(now)
        if remaining <= 0 {
            return "\(count) · expiring"
        }
        return "\(count) · expires in \(compactDurationString(remaining))"
    }
}

/// "2h 05m", "3d 4h", "45m".
public func compactDurationString(_ interval: TimeInterval) -> String {
    let totalMinutes = max(Int(interval / 60), 0)
    let days = totalMinutes / (24 * 60)
    let hours = (totalMinutes % (24 * 60)) / 60
    let minutes = totalMinutes % 60
    if days > 0 {
        return hours > 0 ? "\(days)d \(hours)h" : "\(days)d"
    }
    if hours > 0 {
        return minutes > 0 ? "\(hours)h \(String(format: "%02d", minutes))m" : "\(hours)h"
    }
    return "\(max(minutes, 1))m"
}

public enum QuotaSignalSeverity: String, Codable, Hashable {
    case info
    case warning
    case critical
}

public struct QuotaSignal: Codable, Identifiable, Equatable, Hashable {
    public let id: UUID
    public let kind: QuotaSignalKind
    public let title: String
    public let message: String
    public let severity: QuotaSignalSeverity
    public let confidence: Double?
    public let windowLabel: String?
    public let detectedAt: Date
    /// Finer reset classification; nil for signals that are not about resets
    /// or that came from a build predating the classification.
    public let resetKind: QuotaResetKind?
    /// False for a standing notice refreshed for display. Older snapshots
    /// omit this field and keep their existing alert behavior.
    public let announcementEligible: Bool?

    public var confidenceText: String? {
        guard let confidence else { return nil }
        return "\(Int((confidence * 100).rounded()))% confidence"
    }

    public init(
        id: UUID = UUID(),
        kind: QuotaSignalKind,
        title: String,
        message: String,
        severity: QuotaSignalSeverity,
        confidence: Double? = nil,
        windowLabel: String? = nil,
        detectedAt: Date = Date(),
        resetKind: QuotaResetKind? = nil,
        announcementEligible: Bool? = nil
    ) {
        self.id = id
        self.kind = kind
        self.title = title
        self.message = message
        self.severity = severity
        self.confidence = confidence
        self.windowLabel = windowLabel
        self.detectedAt = detectedAt
        self.resetKind = resetKind
        self.announcementEligible = announcementEligible
    }
}

/// Content-based identity for a `QuotaSignal`, used to spot the same signal
/// arriving from two sources. `QuotaSignal`'s own `Hashable` conformance
/// includes `id` and `detectedAt`, so it treats re-reports as distinct.
struct QuotaSignalIdentity: Hashable {
    let kind: QuotaSignalKind
    let windowLabel: String?
    let title: String
    let message: String

    init(_ signal: QuotaSignal) {
        kind = signal.kind
        windowLabel = signal.windowLabel
        title = signal.title
        message = signal.message
    }
}

