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

    // MARK: Windows

    // MARK: Helpers

}

