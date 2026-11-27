import CryptoKit
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Recent Signals

public enum QuotaSignalKind: String, Codable, Hashable {
    case unexpectedRecovery
    case scheduledReset
}

/// What kind of usage-limit reset a signal (or ledger entry) describes.
///
/// `QuotaSignalKind` stays a two-case enum so snapshots published to CloudKit
/// keep decoding on older iOS builds; this finer classification rides along
/// as an optional field that older decoders simply ignore.
public enum QuotaResetKind: String, Codable, Hashable, CaseIterable {
    /// The window's own reset time passed and the meter started over.
    case scheduled
    /// One window came back early, out of sequence — a provider gift, or a
    /// banked reset redeemed on a provider that does not report credits.
    case gifted
    /// Several windows of the same provider reset together: the "we've reset
    /// everyone's limits" celebration pattern.
    case providerWide
    /// A banked (earned) reset credit was consumed and the window restarted.
    case bankedRedeemed
    /// A banked reset credit is available to redeem.
    case bankedAvailable

    /// Whether this kind describes a reset that actually happened (as opposed
    /// to one that is merely available).
    public var isResetEvent: Bool {
        self != .bankedAvailable
    }

    /// Resets the user did not schedule or trigger themselves count toward the
    /// "N resets · 7d" tally and earn a celebration.
    public var isIndependentReset: Bool {
        switch self {
        case .gifted, .providerWide:
            return true
        case .scheduled, .bankedRedeemed, .bankedAvailable:
            return false
        }
    }

    public var title: String {
        switch self {
        case .scheduled: return "Scheduled reset"
        case .gifted: return "Gifted reset"
        case .providerWide: return "Provider-wide reset"
        case .bankedRedeemed: return "Banked reset redeemed"
        case .bankedAvailable: return "Reset available"
        }
    }

    public var systemImageName: String {
        switch self {
        case .scheduled: return "arrow.clockwise.circle"
        case .gifted: return "gift"
        case .providerWide: return "party.popper"
        case .bankedRedeemed: return "checkmark.seal"
        case .bankedAvailable: return "ticket"
        }
    }
}

