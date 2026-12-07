import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - DevinProviderClient (extension)

extension DevinProviderClient {
    /// - Parameter accountQualifier: Set when several accounts share one
    ///   reading, to keep their meters apart ("account 2"); nil for a single
    ///   account, whose labels stay plain. Never derived from the account's
    ///   identity, see `mergeSnapshots`.
    /// - Parameter reportsStaleness: Whether expired windows raise the "reading
    ///   is stale" warning. False for a signed-out account's leftover row,
    ///   which opening Devin would not refresh.
    func makeSnapshot(
        from state: DevinStateSnapshot,
        accountQualifier: String?,
        reportsStaleness: Bool = true
    ) -> QuotaSnapshot {
        let planInfo = state.planInfo
        let localMetadata = state.localMetadata
        let now = Date()

        func qualified(_ label: String) -> String {
            guard let accountQualifier else { return label }
            return "\(label) (\(accountQualifier))"
        }

        var windows: [QuotaWindow] = []
        var balances: [QuotaBalance] = []
        var stats: [QuotaStat] = []
        var signals: [QuotaSignal] = []

        var dailyUsedPercent: Double? = nil
        var dailyResetDate: Date? = nil

        if let remaining = planInfo.quotaUsage?.dailyRemainingPercent {
            dailyUsedPercent = max(0, 100 - Double(remaining))
            dailyResetDate = planInfo.quotaUsage?.dailyResetAtUnix.map { Date(timeIntervalSince1970: TimeInterval($0)) }
        } else if let usage = planInfo.usage, usage.messages > 0 {
            dailyUsedPercent = (Double(usage.usedMessages) / Double(usage.messages)) * 100
        }

        // A window whose reset has already passed describes a period that
        // ended: the cache was never refreshed because only the editor writes
        // it. Rendering it as a live meter states something untrue, so it is
        // dropped and reported as stale instead.
        var expiredWindowLabels: [String] = []

        if !planInfo.hideDailyQuota, let used = dailyUsedPercent {
            let resetDate = dailyResetDate ?? Date(timeIntervalSince1970: TimeInterval(planInfo.endTimestamp / 1000))
            let label = qualified("Daily quota")
            if resetDate > now {
                windows.append(
                    QuotaWindow(
                        label: label,
                        windowKind: .session,
                        used: used,
                        total: 100,
                        resetDate: resetDate,
                        unit: "%",
                        subtitle: "Resets daily"
                    )
                )
            } else {
                expiredWindowLabels.append(label)
            }
        }

        var weeklyUsedPercent: Double? = nil
        var weeklyResetDate: Date? = nil

        if let remaining = planInfo.quotaUsage?.weeklyRemainingPercent {
            weeklyUsedPercent = max(0, 100 - Double(remaining))
            weeklyResetDate = planInfo.quotaUsage?.weeklyResetAtUnix.map { Date(timeIntervalSince1970: TimeInterval($0)) }
        } else if let usage = planInfo.usage, usage.flowActions > 0 {
            weeklyUsedPercent = (Double(usage.usedFlowActions) / Double(usage.flowActions)) * 100
        }

        if !planInfo.hideWeeklyQuota, let used = weeklyUsedPercent {
            let resetDate = weeklyResetDate ?? Date(timeIntervalSince1970: TimeInterval(planInfo.endTimestamp / 1000))
            let label = qualified("Weekly quota")
            if resetDate > now {
                windows.append(
                    QuotaWindow(
                        label: label,
                        windowKind: .weekly,
                        used: used,
                        total: 100,
                        resetDate: resetDate,
                        unit: "%",
                        subtitle: "Resets weekly"
                    )
                )
            } else {
                expiredWindowLabels.append(label)
            }
        }

        if let overageBalanceMicros = planInfo.quotaUsage?.overageBalanceMicros {
            // Kept signed, as Devin's own popover shows it: a negative
            // balance is extra usage consumed past the plan's quota (owed),
            // not credit. Clamping it to $0 hid real overage spend.
            let balance = Double(overageBalanceMicros) / 1_000_000.0
            balances.append(
                QuotaBalance(
                    label: qualified("Extra usage balance"),
                    amount: balance,
                    unit: "$",
                    subtitle: "Extra usage balance",
                    // Newer caches write a zero billing period; 1970 is not a
                    // reset date.
                    resetDate: planInfo.endTimestamp > 0
                        ? Date(timeIntervalSince1970: TimeInterval(planInfo.endTimestamp / 1000))
                        : nil
                )
            )
        }

        if let usage = planInfo.usage {
            stats.append(
                QuotaStat(
                    label: "Messages Allowed",
                    value: Double(usage.messages),
                    unit: "msgs",
                    subtitle: "Plan limit"
                )
            )
            stats.append(
                QuotaStat(
                    label: "Messages Used",
                    value: Double(usage.usedMessages),
                    unit: "msgs",
                    subtitle: "Consumed so far"
                )
            )
            stats.append(
                QuotaStat(
                    label: "Messages Remaining",
                    value: Double(usage.remainingMessages ?? 0),
                    unit: "msgs",
                    subtitle: "Still available"
                )
            )
            stats.append(
                QuotaStat(
                    label: "Flow Actions Allowed",
                    value: Double(usage.flowActions),
                    unit: "actions",
                    subtitle: "Plan limit"
                )
            )
            stats.append(
                QuotaStat(
                    label: "Flow Actions Used",
                    value: Double(usage.usedFlowActions),
                    unit: "actions",
                    subtitle: "Consumed so far"
                )
            )
            stats.append(
                QuotaStat(
                    label: "Flow Actions Remaining",
                    value: Double(usage.remainingFlowActions ?? 0),
                    unit: "actions",
                    subtitle: "Still available"
                )
            )
            stats.append(
                QuotaStat(
                    label: "Flex Credits Allowed",
                    value: Double(usage.flexCredits),
                    unit: "credits",
                    subtitle: "Plan limit"
                )
            )
            stats.append(
                QuotaStat(
                    label: "Flex Credits Used",
                    value: Double(usage.usedFlexCredits),
                    unit: "credits",
                    subtitle: "Consumed so far"
                )
            )
            stats.append(
                QuotaStat(
                    label: "Flex Credits Remaining",
                    value: Double(usage.remainingFlexCredits ?? 0),
                    unit: "credits",
                    subtitle: "Still available"
                )
            )
        }

        if let teamsTier = planInfo.teamsTier {
            stats.append(
                QuotaStat(
                    label: "Team Tier",
                    value: Double(teamsTier),
                    unit: "tier",
                    subtitle: "Plan tier"
                )
            )
        }

        if let spaceCount = localMetadata?.spaceCount {
            stats.append(
                QuotaStat(
                    label: "Workspace Spaces",
                    value: Double(spaceCount),
                    unit: "spaces",
                    subtitle: "Cached cascade/workspace entries"
                )
            )
        }

        if let resourceLinkCount = localMetadata?.resourceLinkCount {
            stats.append(
                QuotaStat(
                    label: "Resource Links",
                    value: Double(resourceLinkCount),
                    unit: "links",
                    subtitle: "Local resources mapped to spaces"
                )
            )
        }

        if let latestSpaceAccessDate = localMetadata?.latestSpaceAccessDate {
            let daysSinceAccess = max(0, Date().timeIntervalSince(latestSpaceAccessDate) / 86_400)
            stats.append(
                QuotaStat(
                    label: "Space Activity Age",
                    value: daysSinceAccess,
                    unit: "days",
                    subtitle: "Since the newest tracked access"
                )
            )
        }

        if let lastSessionDate = localMetadata?.lastSessionDate {
            let daysSinceSession = max(0, Date().timeIntervalSince(lastSessionDate) / 86_400)
            stats.append(
                QuotaStat(
                    label: "Session Age",
                    value: daysSinceSession,
                    unit: "days",
                    subtitle: "Since Devin telemetry last recorded activity"
                )
            )
        }

        // Every Devin signal below describes the *contents* of the cache file,
        // not something observed at this instant. Stamping them with `now` made
        // the snapshot differ on every sync, which changed its CloudKit status
        // hash and pushed a background APNs update to every device — for a
        // reading that had not changed since the last one.
        let observedAt = state.cachedAt ?? now

        if planInfo.hasBillingWritePermissions == true {
            signals.append(
                QuotaSignal(
                    kind: .unexpectedRecovery,
                    title: "Billing write permissions enabled",
                    message: "The local Devin cache reports billing write access is available.",
                    severity: .info,
                    detectedAt: observedAt
                )
            )
        }

        if let gracePeriodStatus = planInfo.gracePeriodStatus, gracePeriodStatus != 0 {
            signals.append(
                QuotaSignal(
                    kind: .unexpectedRecovery,
                    title: "Grace period state \(gracePeriodStatus)",
                    message: "The local cache reports a non-zero grace period status.",
                    severity: .info,
                    detectedAt: observedAt
                )
            )
        }

        if reportsStaleness, !expiredWindowLabels.isEmpty {
            let names = expiredWindowLabels.joined(separator: " and ")
            let age = state.cachedAt.map { cachedAt -> String in
                let days = Calendar.current.dateComponents([.day], from: cachedAt, to: now).day ?? 0
                return days > 0 ? " The cache was last written \(days) day\(days == 1 ? "" : "s") ago." : ""
            } ?? ""
            signals.append(
                QuotaSignal(
                    kind: .scheduledReset,
                    title: "Devin quota reading is stale",
                    message: "\(names) covered a period that has already reset, so \(expiredWindowLabels.count == 1 ? "it is" : "they are") hidden rather than shown as current.\(age) Only the Devin app refreshes this cache — open it, or reopen its settings panel, to update.",
                    severity: .warning,
                    detectedAt: observedAt
                )
            )
        }

        var events: [UsageEvent] = []
        if let lastSessionDate = localMetadata?.lastSessionDate {
            events.append(UsageEvent(timestamp: lastSessionDate, type: .activity))
        }

        return QuotaSnapshot(
            providerID: .devin,
            displayName: "Devin",
            planName: planInfo.planName,
            windows: windows,
            stats: stats,
            balances: balances,
            signals: signals,
            events: events,
            fetchState: .success,
            // The data is only as fresh as the editor's last write, so report
            // that rather than the moment this snapshot was assembled.
            fetchedAt: state.cachedAt ?? now,
            accountFingerprint: Self.accountFingerprint(for: [state])
        )
    }
}
