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
public struct QuotaResetDetector {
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

    public static let bankedResetWindowLabel = "Banked reset"

    public let configuration: Configuration

    public init(configuration: Configuration = Configuration()) {
        self.configuration = configuration
    }

    // MARK: Observe

    public func observe(_ snapshot: QuotaSnapshot, state previousState: ProviderState?) -> Outcome {
        var state = previousState ?? ProviderState()
        guard snapshot.fetchState.isHealthy else {
            return Outcome(state: state, signals: [], events: [])
        }

        let now = snapshot.fetchedAt
        var signals: [QuotaSignal] = []
        var events: [QuotaResetEvent] = []

        let creditOutcome = observeCredits(snapshot, state: &state, now: now)
        signals += creditOutcome.signals
        events += creditOutcome.events

        var confirmations: [WindowConfirmation] = []
        var candidates: [WindowCandidate] = []

        for window in snapshot.windows {
            guard window.hasExplicitLimit,
                  let total = window.total,
                  total > 0,
                  !window.isCurrencyMetric else {
                continue
            }

            let key = WindowKey(window: window).string
            var track = state.windows[key] ?? WindowTrack(key: key, label: window.label)
            track.label = window.label

            let observation = Observation(
                at: now,
                fraction: min(max(window.used / total, 0), 1),
                used: window.used,
                total: total,
                resetDate: window.resetDate
            )

            // A cached reading served again carries the same timestamp; it
            // says nothing new.
            if let last = track.observations.last, now <= last.at {
                state.windows[key] = track
                continue
            }

            let previous = track.observations.last
            let period = window.inferredPeriodDuration(providerID: snapshot.providerID)
                ?? previous.flatMap { prior in
                    prior.resetDate.map { max($0.timeIntervalSince(prior.at), 60 * 60) }
                }
                ?? 7 * 24 * 60 * 60

            // 1. Judge any pending drop against this reading.
            if let pending = track.pending {
                let age = now.timeIntervalSince(pending.observedAt)
                let expiry = pending.needsUsageResumption
                    ? configuration.lockoutPendingExpiry
                    : configuration.pendingExpiry
                if age > expiry {
                    track.pending = nil
                } else if age >= configuration.confirmationGap {
                    let bounceLine = pending.fromFraction - 0.5 * (pending.fromFraction - pending.toFraction)
                    let held = observation.fraction <= bounceLine
                    let jumpedNow = pending.resetDateJumped
                        || resetDateJumped(from: pending.previousResetDate, to: observation.resetDate, period: period)
                    let usageResumed = observation.fraction > pending.toFraction + 0.005
                    let lockoutSatisfied = !pending.needsUsageResumption || jumpedNow || usageResumed

                    if held && lockoutSatisfied {
                        confirmations.append(
                            WindowConfirmation(
                                key: key,
                                window: window,
                                pending: pending,
                                period: period,
                                confirmedAt: now,
                                resetDateJumped: jumpedNow
                            )
                        )
                        track.pending = nil
                    } else if !held {
                        // It bounced back: a flapping source, not a reset.
                        track.pending = nil
                    }
                    // Otherwise the drop held but the lockout guard still
                    // waits for usage to resume; keep it pending.
                }
            }

            // 2. Compare with the previous reading for a new drop.
            if track.pending == nil,
               let previous,
               now.timeIntervalSince(previous.at) >= configuration.minimumObservationGap,
               abs(previous.total - total) <= max(1, previous.total * 0.05) {
                if !track.armed, observation.fraction >= configuration.rearmFraction {
                    track.armed = true
                }

                let drop = previous.fraction - observation.fraction
                let scheduledPassed = previous.resetDate.map {
                    $0 <= now.addingTimeInterval(configuration.scheduledTolerance)
                } ?? false

                if scheduledPassed, previous.fraction >= 0.15, observation.fraction <= 0.15, drop >= 0.10 {
                    let (signal, event) = scheduledReset(
                        snapshot: snapshot,
                        window: window,
                        previous: previous,
                        current: observation
                    )
                    signals.append(signal)
                    events.append(event)
                    track.armed = true
                } else if track.armed,
                          let previousResetDate = previous.resetDate,
                          previousResetDate.timeIntervalSince(now) >= configuration.minimumEarlyLead {
                    let clean = previous.fraction >= configuration.cleanResetFloor
                        && observation.fraction <= configuration.cleanResetCeiling
                        && drop >= configuration.minimumDrop
                    let strong = previous.fraction >= configuration.strongRecoveryFloor
                        && drop >= configuration.strongRecoveryDrop
                        && observation.fraction <= configuration.strongRecoveryCeiling
                    let cooledDown = track.lastConfirmedAt.map {
                        now.timeIntervalSince($0) >= configuration.perWindowCooldown
                    } ?? true

                    if (clean || strong) && cooledDown {
                        candidates.append(
                            WindowCandidate(
                                key: key,
                                window: window,
                                period: period,
                                pending: PendingReset(
                                    observedAt: now,
                                    fromFraction: previous.fraction,
                                    toFraction: observation.fraction,
                                    previousResetDate: previousResetDate,
                                    newResetDate: observation.resetDate,
                                    resetDateJumped: resetDateJumped(
                                        from: previousResetDate,
                                        to: observation.resetDate,
                                        period: period
                                    ),
                                    needsUsageResumption: configuration.lockoutProneProviders.contains(snapshot.providerID)
                                )
                            )
                        )
                    }
                }
            }

            track.observations.append(observation)
            if track.observations.count > configuration.maxObservations {
                track.observations.removeFirst(track.observations.count - configuration.maxObservations)
            }
            state.windows[key] = track
        }

        // 3. Resolve this sweep's candidates.
        let redeemedNow = creditOutcome.redeemedNow
        let siblingCount = candidates.count + confirmations.count
        for candidate in candidates {
            let isShort = candidate.period <= configuration.shortWindowMaximumPeriod
            if isShort && siblingCount < configuration.providerWideMinimumWindows && !redeemedNow {
                continue
            }
            if redeemedNow {
                // Provider-reported corroboration: no need to wait a sweep.
                confirmations.append(
                    WindowConfirmation(
                        key: candidate.key,
                        window: candidate.window,
                        pending: candidate.pending,
                        period: candidate.period,
                        confirmedAt: now,
                        resetDateJumped: candidate.pending.resetDateJumped
                    )
                )
            } else if var track = state.windows[candidate.key] {
                // A sibling dropping alongside is corroboration enough to
                // skip the lockout guard: a lockout empties one meter, a
                // celebration empties them all.
                let pending = candidate.pending
                track.pending = PendingReset(
                    observedAt: pending.observedAt,
                    fromFraction: pending.fromFraction,
                    toFraction: pending.toFraction,
                    previousResetDate: pending.previousResetDate,
                    newResetDate: pending.newResetDate,
                    resetDateJumped: pending.resetDateJumped,
                    needsUsageResumption: pending.needsUsageResumption
                        && siblingCount < configuration.providerWideMinimumWindows
                )
                state.windows[candidate.key] = track
            }
        }

        // 4. Classify and emit the confirmed resets.
        let confirmedCount = confirmations.count
        let kind: QuotaResetKind
        if redeemedNow {
            kind = .bankedRedeemed
        } else if confirmedCount >= configuration.providerWideMinimumWindows {
            kind = .providerWide
        } else {
            kind = .gifted
        }

        for confirmation in confirmations {
            let isShort = confirmation.period <= configuration.shortWindowMaximumPeriod
            if isShort && kind == .gifted {
                // A five-hour window on its own: nothing to report, and
                // nothing to disarm.
                continue
            }
            guard var track = state.windows[confirmation.key] else { continue }
            track.lastConfirmedAt = confirmation.confirmedAt
            track.armed = false
            state.windows[confirmation.key] = track

            let (signal, event) = confirmedReset(
                snapshot: snapshot,
                confirmation: confirmation,
                kind: kind,
                siblingCount: confirmedCount
            )
            signals.append(signal)
            events.append(event)
        }

        return Outcome(state: state, signals: signals, events: events)
    }

    // MARK: Credits

    struct CreditOutcome {
        let signals: [QuotaSignal]
        let events: [QuotaResetEvent]
        let redeemedNow: Bool
    }

    // MARK: Windows

    private struct WindowCandidate {
        let key: String
        let window: QuotaWindow
        let period: TimeInterval
        let pending: PendingReset
    }

    struct WindowConfirmation {
        let key: String
        let window: QuotaWindow
        let pending: PendingReset
        let period: TimeInterval
        let confirmedAt: Date
        let resetDateJumped: Bool
    }

    // MARK: Helpers

    private struct WindowKey {
        let string: String

        init(window: QuotaWindow) {
            string = [
                window.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                window.windowKind.rawValue,
                window.unit.lowercased()
            ].joined(separator: "|")
        }
    }

}

