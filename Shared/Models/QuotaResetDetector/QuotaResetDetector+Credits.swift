import Combine
import Foundation


// MARK: - QuotaResetDetector (extension)

extension QuotaResetDetector {
    func observeCredits(
        _ snapshot: QuotaSnapshot,
        state: inout ProviderState,
        now: Date
    ) -> CreditOutcome {
        guard let summary = snapshot.resetCredits else {
            return CreditOutcome(signals: [], events: [], redeemedNow: false)
        }

        var signals: [QuotaSignal] = []
        var events: [QuotaResetEvent] = []
        var redeemedNow = false
        let historyIDs = summary.history.map(\.id)

        guard var track = state.credits else {
            // First sighting: nothing to diff against, but an already-banked
            // reset is worth announcing.
            var fresh = CreditTrack(
                lastAvailableCount: summary.availableCount,
                seenEventIDs: Array(historyIDs.prefix(200)),
                announcedAvailableAt: nil,
                announcedExpiringAt: nil,
                lastRedeemedAt: nil
            )
            if summary.availableCount > 0 {
                fresh.announcedAvailableAt = now
                fresh.announcedExpiringAt = snapshot.providerID != .openai && isExpiringSoon(summary, now: now) ? now : nil
                signals.append(availableSignal(snapshot: snapshot, summary: summary, detectedAt: now, now: now))
            }
            state.credits = fresh
            return CreditOutcome(signals: signals, events: events, redeemedNow: false)
        }

        let seen = Set(track.seenEventIDs)
        let newEvents = summary.history.filter { !seen.contains($0.id) }
        let recentCutoff = now.addingTimeInterval(-24 * 60 * 60)
        let usedEventNow = newEvents.contains { $0.kind == .used && $0.occurredAt >= recentCutoff }
        let grantedEventNow = newEvents.contains {
            $0.kind == .granted && $0.occurredAt >= recentCutoff
                && $0.occurredAt > (track.announcedAvailableAt ?? .distantPast)
        }

        if summary.availableCount < track.lastAvailableCount || usedEventNow {
            redeemedNow = true
            track.lastRedeemedAt = now
            let usedAt = newEvents.filter { $0.kind == .used }.map(\.occurredAt).max() ?? now
            let remaining = summary.availableCount
            let message = remaining > 0
                ? "A banked usage-limit reset was redeemed. \(remaining == 1 ? "1 reset" : "\(remaining) resets") still banked."
                : "A banked usage-limit reset was redeemed."
            signals.append(
                QuotaSignal(
                    kind: .unexpectedRecovery,
                    title: "Banked reset redeemed",
                    message: message,
                    severity: .info,
                    confidence: 0.98,
                    windowLabel: Self.bankedResetWindowLabel,
                    detectedAt: usedAt,
                    resetKind: .bankedRedeemed
                )
            )
            events.append(
                QuotaResetEvent(
                    id: "credit|\(snapshot.accountKey.rawValue)|used|\(Int(usedAt.timeIntervalSince1970))",
                    providerID: snapshot.providerID,
                    accountSlot: snapshot.accountSlot,
                    windowLabel: nil,
                    kind: .bankedRedeemed,
                    occurredAt: usedAt,
                    confidence: 0.98,
                    source: .providerReported,
                    summary: "Banked reset redeemed"
                )
            )
        }

        if summary.availableCount > 0 {
            let newlyAvailable = summary.availableCount > track.lastAvailableCount
                || grantedEventNow
                || track.announcedAvailableAt == nil
            if newlyAvailable {
                track.announcedAvailableAt = now
                // Codex announces grants only. Other providers retain their
                // existing once-per-credit expiry reminder.
                track.announcedExpiringAt = snapshot.providerID != .openai && isExpiringSoon(summary, now: now) ? now : nil
                signals.append(availableSignal(snapshot: snapshot, summary: summary, detectedAt: now, now: now))
            } else if snapshot.providerID != .openai,
                      let expiry = summary.nearestExpiry,
                      expiry.timeIntervalSince(now) <= configuration.expiringSoonLead,
                      expiry > now,
                      track.announcedExpiringAt == nil {
                track.announcedExpiringAt = now
                signals.append(availableSignal(snapshot: snapshot, summary: summary, detectedAt: now, now: now))
            } else if let announcedAt = snapshot.providerID == .openai
                        ? track.announcedAvailableAt : (track.announcedExpiringAt ?? track.announcedAvailableAt) {
                // Keep the standing notice visible without re-alerting.
                signals.append(availableSignal(snapshot: snapshot, summary: summary, detectedAt: announcedAt, now: now, announcementEligible: false))
            }
        } else {
            track.announcedAvailableAt = nil
            track.announcedExpiringAt = nil
        }

        track.lastAvailableCount = summary.availableCount
        track.seenEventIDs = Array((historyIDs + track.seenEventIDs).reduce(into: [String]()) { list, id in
            if !list.contains(id) { list.append(id) }
        }.prefix(200))
        state.credits = track

        return CreditOutcome(signals: signals, events: events, redeemedNow: redeemedNow)
    }
    func isExpiringSoon(_ summary: QuotaResetCreditSummary, now: Date) -> Bool {
        guard let expiry = summary.nearestExpiry else { return false }
        return expiry > now && expiry.timeIntervalSince(now) <= configuration.expiringSoonLead
    }
    func availableSignal(
        snapshot: QuotaSnapshot,
        summary: QuotaResetCreditSummary,
        detectedAt: Date,
        now: Date,
        announcementEligible: Bool = true
    ) -> QuotaSignal {
        var message = summary.availableCount == 1
            ? "1 usage-limit reset is banked"
            : "\(summary.availableCount) usage-limit resets are banked"
        if let expiry = summary.nearestExpiry {
            let remaining = expiry.timeIntervalSince(now)
            if remaining > 0 {
                message += " and expires in \(compactDurationString(remaining)) (\(Self.clockString(expiry)))"
            } else {
                message += " and is expiring"
            }
        }
        message += "."
        if let hint = summary.redeemHint, !hint.isEmpty {
            message += " \(hint)"
        }
        let expiringSoon = summary.nearestExpiry.map { $0.timeIntervalSince(now) <= configuration.expiringSoonLead } ?? false
        return QuotaSignal(
            kind: .unexpectedRecovery,
            title: expiringSoon ? "Banked reset expiring soon" : "Usage-limit reset available",
            message: message,
            severity: expiringSoon ? .warning : .info,
            confidence: nil,
            windowLabel: Self.bankedResetWindowLabel,
            detectedAt: detectedAt,
            resetKind: .bankedAvailable,
            announcementEligible: announcementEligible
        )
    }
}
