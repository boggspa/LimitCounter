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








}

