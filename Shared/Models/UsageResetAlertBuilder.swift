import Foundation
import CryptoKit





// MARK: - UsageResetAlertBuilder

public enum UsageResetAlertBuilder {
    public nonisolated static let defaultFreshnessWindow: TimeInterval = 15 * 60

    public nonisolated static func resetAlerts(
        from snapshots: [QuotaSnapshot],
        noticedAt: Date = Date(),
        freshnessWindow: TimeInterval? = defaultFreshnessWindow
    ) -> [CloudAlertPayload] {
        snapshots.compactMap {
            resetAlert(for: $0, noticedAt: noticedAt, freshnessWindow: freshnessWindow)
        }
    }

    public nonisolated static func resetAlert(
        for snapshot: QuotaSnapshot,
        noticedAt: Date = Date(),
        freshnessWindow: TimeInterval? = defaultFreshnessWindow
    ) -> CloudAlertPayload? {
        guard snapshot.providerID != .heatmap,
              snapshot.providerID != .codexTelemetry,
              snapshot.fetchState.isHealthy else {
            return nil
        }

        let freshSignals = snapshot.signals.filter { signal in
            guard signal.announcementEligible != false else { return false }
            guard let freshnessWindow else { return true }
            return abs(noticedAt.timeIntervalSince(signal.detectedAt)) <= freshnessWindow
        }

        let resetSignals = freshSignals
            .filter(isUsageResetSignal)
            .sorted { lhs, rhs in
                if lhs.detectedAt == rhs.detectedAt {
                    return resetSignalRank(lhs.kind) < resetSignalRank(rhs.kind)
                }
                return lhs.detectedAt > rhs.detectedAt
            }

        let available = freshSignals
            .filter { $0.resetKind == .bankedAvailable && CloudAlertPayload.bankedAvailabilityIsCurrent(in: snapshot, announcedAt: $0.detectedAt) }
            .max { $0.detectedAt < $1.detectedAt }
        let newCreditAfterRedemption = available.map { notice in
            resetSignals.allSatisfy { $0.resetKind == .bankedRedeemed && $0.detectedAt <= notice.detectedAt }
        } ?? false

        if !resetSignals.isEmpty && !newCreditAfterRedemption {
            let labels = uniqueWindowLabels(from: resetSignals)
            let labelSummary = listSummary(labels)
            let kind: CloudAlertKind = resetSignals.contains { $0.kind == .unexpectedRecovery }
                ? .unexpectedRecovery
                : .scheduledReset
            let resetKind = dominantResetKind(of: resetSignals, alertKind: kind)
            let newestSignalDate = resetSignals.map(\.detectedAt).max() ?? noticedAt
            let title = resetAlertTitle(displayName: snapshot.accountDisplayName, resetKind: resetKind)
            let body = resetAlertBody(
                labels: labels,
                signals: resetSignals,
                noticedAt: noticedAt
            )
            // The account key sits where the provider raw value used to: the
            // primary account's signatures are unchanged, and a secondary
            // account's reset can never be deduplicated away as the primary's.
            // Add cloud metadata locally too, so publishing the same reset
            // never gives it a second deduplication identity.
            let signature = [
                "reset",
                snapshot.accountKey.rawValue,
                kind.rawValue,
                String(Int(newestSignalDate.timeIntervalSince1970)),
                labelSummary,
                resetKind.rawValue
            ].joined(separator: "|")

            return CloudAlertPayload(
                providerID: snapshot.providerID,
                title: title,
                body: body,
                signature: CloudAlertPayload.cloudSignature(
                    signature,
                    account: snapshot.accountKey,
                    label: snapshot.accountBadgeText
                ),
                createdAt: noticedAt,
                windowLabel: labelSummary,
                kind: kind,
                resetKind: resetKind,
                accountSlot: snapshot.accountSlot,
                accountLabel: snapshot.accountBadgeText
            )
        }

        // No reset happened, but a banked one may be waiting to be redeemed.
        guard let available else { return nil }

        let label = available.windowLabel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let labelSummary = (label?.isEmpty == false ? label : nil) ?? "Banked reset"
        let signature = [
            "reset",
            snapshot.accountKey.rawValue,
            CloudAlertKind.resetAvailable.rawValue,
            String(Int(available.detectedAt.timeIntervalSince1970)),
            labelSummary,
            QuotaResetKind.bankedAvailable.rawValue
        ].joined(separator: "|")

        return CloudAlertPayload(
            providerID: snapshot.providerID,
            title: "\(snapshot.accountDisplayName) reset available",
            body: "\(available.message) Noticed at \(clockString(for: noticedAt)).",
            signature: CloudAlertPayload.cloudSignature(
                signature,
                account: snapshot.accountKey,
                label: snapshot.accountBadgeText
            ),
            createdAt: noticedAt,
            windowLabel: labelSummary,
            kind: .resetAvailable,
            resetKind: .bankedAvailable,
            accountSlot: snapshot.accountSlot,
            accountLabel: snapshot.accountBadgeText
        )
    }

    /// The single classification an alert carries when its signals disagree:
    /// a provider-wide reset outranks a solo gift, and either outranks a
    /// banked redemption, so the loudest true thing wins.
    private nonisolated static func dominantResetKind(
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

    private nonisolated static func resetAlertTitle(displayName: String, resetKind: QuotaResetKind) -> String {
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
    private nonisolated static func isUsageResetSignal(_ signal: QuotaSignal) -> Bool {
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

    private nonisolated static func resetSignalRank(_ kind: QuotaSignalKind) -> Int {
        switch kind {
        case .unexpectedRecovery:
            return 0
        case .scheduledReset:
            return 1
        }
    }

    private nonisolated static func uniqueWindowLabels(from signals: [QuotaSignal]) -> [String] {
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

    private nonisolated static func resetAlertBody(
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

    private nonisolated static func listSummary(_ labels: [String]) -> String {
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

    private nonisolated static func clockString(for date: Date) -> String {
        let formatter = DateFormatter()
        formatter.timeStyle = .short
        formatter.dateStyle = .none
        return formatter.string(from: date)
    }
}

