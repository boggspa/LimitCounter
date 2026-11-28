import Combine
import Foundation

// MARK: - Detector

/// Turns successive quota readings into classified reset events.
///
/// The previous detector compared one reading with the one before it and
/// fired on anything that looked like a drop. Two things made that noisy:
/// a rolling window whose reset estimate drifts forward while usage is low
/// read as "reset window restarted" on every refresh (six Codex Spark
/// "early resets" in five days), and a scraped meter that flapped between
/// 0% and 100% produced a fresh alert per flap (five Qwen "resets" in an
/// hour). This detector keeps a short observation trail per window, treats
/// a drop as *pending* until the next reading confirms it held, never counts
/// reset-date movement as a reset on its own, requires a sibling window or a
/// provider-reported credit before believing a five-hour window reset
/// early, and rate-limits confirmed resets to one per window per day.
///
/// Provider-reported reset credits (Codex today, Qwen's console count) are
/// diffed first, so a weekly window that restarts in the same sweep a credit
/// disappears is classified as a redeemed banked reset rather than a gift.
///
/// Pure: `observe` maps (snapshot, state) to (state, signals, events) and
/// keeps no storage of its own, which is what makes it testable.
extension QuotaResetDetector {

    public struct Configuration: Equatable {
        /// Readings closer together than this are not compared for new drops.
        public var minimumObservationGap: TimeInterval = 90
        /// A drop counts as "early" only if the window still had this long to run.
        public var minimumEarlyLead: TimeInterval = 20 * 60
        /// Slack around the previous reset estimate when deciding a drop was scheduled.
        public var scheduledTolerance: TimeInterval = 15 * 60
        /// A clean reset: at least this much used before, ...
        public var cleanResetFloor: Double = 0.30
        /// ... at most this much after, ...
        public var cleanResetCeiling: Double = 0.15
        /// ... and a drop of at least this much.
        public var minimumDrop: Double = 0.25
        /// A strong recovery that never quite reached zero.
        public var strongRecoveryFloor: Double = 0.50
        public var strongRecoveryDrop: Double = 0.35
        public var strongRecoveryCeiling: Double = 0.20
        /// A pending drop is judged against the next reading at least this much later.
        public var confirmationGap: TimeInterval = 60
        /// A pending drop that no reading confirms within this long is forgotten.
        public var pendingExpiry: TimeInterval = 6 * 60 * 60
        /// After a confirmed reset the window must climb back above this before
        /// another reset can be believed.
        public var rearmFraction: Double = 0.20
        /// At most one inferred reset per window in this period.
        public var perWindowCooldown: TimeInterval = 24 * 60 * 60
        /// Windows this short (five-hour allowances) only reset early alongside
        /// a sibling window or a consumed credit.
        public var shortWindowMaximumPeriod: TimeInterval = 6 * 60 * 60
        /// A reset estimate that moves forward by this share of the period
        /// corroborates a restart (it is never sufficient on its own).
        public var resetDateJumpShare: Double = 0.40
        /// Windows resetting together in one sweep for a provider-wide reset.
        public var providerWideMinimumWindows: Int = 2
        public var maxObservations: Int = 12
        /// A banked credit due to expire within this long shows a warning.
        public var expiringSoonLead: TimeInterval = 3 * 60 * 60
        /// Providers whose meter can read as empty while the account is locked
        /// out; a solo weekly drop there must also show usage resuming, or a
        /// reset-date jump, before it is believed.
        public var lockoutProneProviders: Set<ProviderID> = [.kimi]
        public var lockoutPendingExpiry: TimeInterval = 24 * 60 * 60

        public init() {}
    }
    public struct Observation: Codable, Equatable {
        public let at: Date
        public let fraction: Double
        public let used: Double
        public let total: Double
        public let resetDate: Date?

        public init(at: Date, fraction: Double, used: Double, total: Double, resetDate: Date?) {
            self.at = at
            self.fraction = fraction
            self.used = used
            self.total = total
            self.resetDate = resetDate
        }
    }
    public struct PendingReset: Codable, Equatable {
        public let observedAt: Date
        public let fromFraction: Double
        public let toFraction: Double
        public let previousResetDate: Date?
        public let newResetDate: Date?
        public let resetDateJumped: Bool
        public let needsUsageResumption: Bool
    }
    public struct WindowTrack: Codable, Equatable {
        public let key: String
        public var label: String
        public var observations: [Observation]
        public var pending: PendingReset?
        public var lastConfirmedAt: Date?
        public var armed: Bool

        public init(key: String, label: String) {
            self.key = key
            self.label = label
            self.observations = []
            self.pending = nil
            self.lastConfirmedAt = nil
            self.armed = true
        }
    }
    public struct CreditTrack: Codable, Equatable {
        public var lastAvailableCount: Int
        public var seenEventIDs: [String]
        public var announcedAvailableAt: Date?
        public var announcedExpiringAt: Date?
        public var lastRedeemedAt: Date?
    }
    public struct ProviderState: Codable, Equatable {
        public var windows: [String: WindowTrack]
        public var credits: CreditTrack?

        public init(windows: [String: WindowTrack] = [:], credits: CreditTrack? = nil) {
            self.windows = windows
            self.credits = credits
        }
    }
    public struct Outcome {
        public let state: ProviderState
        public let signals: [QuotaSignal]
        public let events: [QuotaResetEvent]
    }
}
