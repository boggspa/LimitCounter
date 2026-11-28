import Combine
import Foundation


// MARK: - QuotaResetDetector (extension)

extension QuotaResetDetector {
    func resetDateJumped(from previous: Date?, to current: Date?, period: TimeInterval) -> Bool {
        guard let previous, let current else { return false }
        return current.timeIntervalSince(previous) >= configuration.resetDateJumpShare * period
    }
    func scheduledReset(
        snapshot: QuotaSnapshot,
        window: QuotaWindow,
        previous: Observation,
        current: Observation
    ) -> (QuotaSignal, QuotaResetEvent) {
        let previousPercent = Self.percent(previous.fraction)
        let currentPercent = Self.percent(current.fraction)
        var message = "Quota refreshed from \(previousPercent)% to \(currentPercent)%."
        if let next = current.resetDate, next > current.at {
            message += " Next reset in \(compactDurationString(next.timeIntervalSince(current.at)))."
        }
        let signal = QuotaSignal(
            kind: .scheduledReset,
            title: "\(window.label) reset",
            message: message,
            severity: .info,
            confidence: 0.95,
            windowLabel: window.label,
            detectedAt: current.at,
            resetKind: .scheduled
        )
        let event = QuotaResetEvent(
            id: Self.eventID(snapshot.accountKey, window.label, .scheduled, current.at),
            providerID: snapshot.providerID,
            accountSlot: snapshot.accountSlot,
            windowLabel: window.label,
            kind: .scheduled,
            occurredAt: current.at,
            fromFraction: previous.fraction,
            toFraction: current.fraction,
            previousResetDate: previous.resetDate,
            newResetDate: current.resetDate,
            confidence: 0.95,
            source: .inferred,
            summary: "\(window.label) reset on schedule (\(previousPercent)% → \(currentPercent)%)"
        )
        return (signal, event)
    }
    func confirmedReset(
        snapshot: QuotaSnapshot,
        confirmation: WindowConfirmation,
        kind: QuotaResetKind,
        siblingCount: Int
    ) -> (QuotaSignal, QuotaResetEvent) {
        let pending = confirmation.pending
        let window = confirmation.window
        let fromPercent = Self.percent(pending.fromFraction)
        let toPercent = Self.percent(pending.toFraction)
        let lead = pending.previousResetDate.map { $0.timeIntervalSince(pending.observedAt) } ?? 0
        let leadText = lead > 0 ? compactDurationString(lead) : "shortly"

        let confidence: Double
        let title: String
        var message: String
        switch kind {
        case .bankedRedeemed:
            confidence = 0.98
            title = "Banked reset redeemed"
            message = "\(window.label) restarted at \(toPercent)% after a banked reset was redeemed (was \(fromPercent)%, \(leadText) before the scheduled reset)."
        case .providerWide:
            confidence = 0.92
            title = "Provider-wide quota reset"
            let others = siblingCount - 1
            let siblingText = others == 1 ? "1 other \(snapshot.displayName) window" : "\(others) other \(snapshot.displayName) windows"
            message = "\(window.label) fell from \(fromPercent)% to \(toPercent)% together with \(siblingText), \(leadText) before the scheduled reset."
        default:
            confidence = confirmation.resetDateJumped ? 0.90 : 0.75
            title = "Usage window reset early"
            message = "\(window.label) reset early: \(fromPercent)% to \(toPercent)%, \(leadText) before the scheduled reset."
        }
        if confirmation.resetDateJumped, let newReset = pending.newResetDate {
            message += " The window restarted; next reset \(Self.dateString(newReset))."
        }

        let signal = QuotaSignal(
            kind: .unexpectedRecovery,
            title: title,
            message: message,
            severity: confidence >= 0.8 ? .warning : .info,
            confidence: confidence,
            windowLabel: window.label,
            detectedAt: confirmation.confirmedAt,
            resetKind: kind
        )
        let event = QuotaResetEvent(
            id: Self.eventID(snapshot.accountKey, window.label, kind, pending.observedAt),
            providerID: snapshot.providerID,
            accountSlot: snapshot.accountSlot,
            windowLabel: window.label,
            kind: kind,
            occurredAt: pending.observedAt,
            fromFraction: pending.fromFraction,
            toFraction: pending.toFraction,
            previousResetDate: pending.previousResetDate,
            newResetDate: pending.newResetDate,
            confidence: confidence,
            source: kind == .bankedRedeemed ? .providerReported : .inferred,
            summary: "\(window.label) \(fromPercent)% → \(toPercent)%"
        )
        return (signal, event)
    }
}
