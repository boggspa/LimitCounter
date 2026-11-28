import Foundation
import CryptoKit



// MARK: - CloudAlertKind

public enum CloudAlertKind: String, Codable, Hashable {
    case scheduledReset
    case unexpectedRecovery
    /// A banked usage-limit reset can be redeemed. Not a reset that happened,
    /// so it never counts toward reset history.
    case resetAvailable
    case threshold
    case error

    public nonisolated var isUsageReset: Bool {
        switch self {
        case .scheduledReset, .unexpectedRecovery:
            return true
        case .resetAvailable, .threshold, .error:
            return false
        }
    }

    /// Whether the alert earns a banner. A scheduled reset is the provider
    /// refreshing every account on the plan at once — expected, already visible
    /// on the card, and not worth interrupting for. It is still recorded in
    /// reset history, so this is narrower than `isUsageReset`: it also suppresses
    /// scheduled-reset payloads published by older builds and replayed from
    /// CloudKit on the next launch.
    public nonisolated var isAnnounceable: Bool {
        switch self {
        case .scheduledReset:
            return false
        case .unexpectedRecovery, .resetAvailable, .threshold, .error:
            return true
        }
    }
}

