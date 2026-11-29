import Foundation
import CryptoKit





// MARK: - UsageResetAlertBuilder

extension UsageResetAlertBuilder {

    /// The single classification an alert carries when its signals disagree:
    /// a provider-wide reset outranks a solo gift, and either outranks a
    /// banked redemption, so the loudest true thing wins.
    nonisolated static func dominantResetKind(
        of signals: [QuotaSignal],
        alertKind: CloudAlertKind
    ) -> QuotaResetKind {
        guard alertKind == .unexpectedRecovery else { return .scheduled }
        let kinds = Set(signals.compactMap(\.resetKind))
        if kinds.contains(.providerWide) { return .providerWide }
        if kinds.contains(.gifted) { return .gifted }
        if kinds.contains(.bankedRedeemed), kinds.count == 1 { return .bankedRedeemed }
        // Legacy signals (no classification) read as an early, independent reset.
        return kinds.isEmpty ? .gifted : (kinds.first ?? .gifted)
    }
    nonisolated static func resetAlertTitle(displayName: String, resetKind: QuotaResetKind) -> String {
        switch resetKind {
        case .scheduled:
            return "\(displayName) reset"
        case .gifted:
            return "\(displayName) reset early"
        case .providerWide:
            return "\(displayName) quotas reset"
        case .bankedRedeemed:
            return "\(displayName) banked reset redeemed"
        case .bankedAvailable:
            return "\(displayName) reset available"
        }
    }
    /// Only an *independent* reset is worth interrupting for — a window that came
    /// back early or off-schedule says something about this account. A scheduled
    /// reset is the provider refreshing everyone on the same plan at the same
    /// time; it is expected, it is already on the card, and alerting on it is
    /// noise. `.scheduledReset` is also the closest kind for a few non-reset
    /// diagnostics (Devin's stale-cache warning), which must never read as
    /// "your quota reset".
    nonisolated static func isUsageResetSignal(_ signal: QuotaSignal) -> Bool {
        // Classified signals (from the reset detector) say exactly what they
        // are; the text heuristics below only remain for signals published by
        // builds that predate the classification.
        if let resetKind = signal.resetKind {
            return resetKind.isResetEvent && resetKind != .scheduled
        }
        switch signal.kind {
        case .scheduledReset:
            return false
        case .unexpectedRecovery:
            let text = "\(signal.title) \(signal.message)".lowercased()
            return text.contains("fell from")
                || text.contains("quota recovery")
                || text.contains("appears refreshed")
                || text.contains("refreshed early")
                || text.contains("reset early")
                || text.contains("reset estimate")
        }
    }
    nonisolated static func resetSignalRank(_ kind: QuotaSignalKind) -> Int {
        switch kind {
        case .unexpectedRecovery:
            return 0
        case .scheduledReset:
            return 1
        }
    }
    nonisolated static func uniqueWindowLabels(from signals: [QuotaSignal]) -> [String] {
        var seen = Set<String>()
        var labels: [String] = []

        for signal in signals {
            let rawLabel = signal.windowLabel ?? signal.title
            let label = rawLabel.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !label.isEmpty else { continue }
            let key = label.lowercased()
            guard seen.insert(key).inserted else { continue }
            labels.append(label)
        }

        return labels.isEmpty ? ["Usage limit"] : labels
    }
    nonisolated static func resetAlertBody(
        labels: [String],
        signals: [QuotaSignal],
        noticedAt: Date
    ) -> String {
        let prefix = labels.count == 1
            ? "\(labels[0]) reset"
            : "\(listSummary(labels)) reset"
        let noticed = "Noticed at \(clockString(for: noticedAt))."
        let details = signals.prefix(2)
            .map { signal -> String in
                if let label = signal.windowLabel, !label.isEmpty {
                    return "\(label): \(signal.message)"
                }
                return signal.message
            }
            .joined(separator: " ")

        if details.isEmpty {
            return "\(prefix). \(noticed)"
        }

        return "\(prefix). \(noticed) \(details)"
    }
    nonisolated static func listSummary(_ labels: [String]) -> String {
        switch labels.count {
        case 0:
            return "Usage limit"
        case 1:
            return labels[0]
        case 2:
            return "\(labels[0]) and \(labels[1])"
        default:
            return labels.dropLast().joined(separator: ", ") + ", and \(labels.last ?? "")"
        }
    }
    nonisolated static func clockString(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        formatter.dateStyle = .none
        return formatter.string(from: date)
    }
}
