import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif

// MARK: - Devin Provider Client

// MARK: - DevinProviderClient
public struct DevinProviderClient: ProviderClient {
    public let providerID: ProviderID = .devin

    public init() {}

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        print("[DevinProvider] Reading cached plan info from local state DB...")

        // Check if user has configured a custom file path
        var customPath: URL?
        var bookmarkData: Data?
        if let path = credentials?.customEndpoint, !path.isEmpty {
            customPath = URL(fileURLWithPath: path)
            print("[DevinProvider] Using configured file path: \(path)")
        }
        // Check for bookmark data in extraFields
        if let bookmarkBase64 = credentials?.extraFields?["bookmarkData"],
           let data = Data(base64Encoded: bookmarkBase64) {
            bookmarkData = data
            print("[DevinProvider] Found security-scoped bookmark data")
        }

        do {
            let states = try DevinLocalStateReader.loadCachedPlanInfo(customPath: customPath, bookmarkData: bookmarkData)
            // Each fetch produces at most one `lastSessionDate` activity
            // marker, and the underlying SQLite value is overwritten when
            // a new session starts — so without enrichment the heatmap
            // only ever shows the most recent session. Merging in prior
            // snapshots' events lets us accumulate session markers over
            // time (content-deduped, so repeating the same lastSessionDate
            // across many fetches collapses to a single marker).
            let multiUser = states.count > 1
            let merged = mergeSnapshots(states, multiUser: multiUser)
            return enrichEventsWithHistory(merged)
        } catch {
            print("[DevinProvider] Failed to read cached plan info: \(error.localizedDescription)")
            throw error as? ProviderFetchError ?? .parsingError(error.localizedDescription)
        }
    }

    private func mergeSnapshots(_ states: [DevinStateSnapshot], multiUser: Bool) -> QuotaSnapshot {
        guard let first = states.first else {
            return QuotaSnapshot(
                providerID: .devin,
                displayName: "Devin",
                planName: "Unknown",
                windows: [],
                stats: [],
                balances: [],
                signals: [],
                events: [],
                fetchState: .success,
                fetchedAt: Date()
            )
        }
        if states.count == 1 {
            return makeSnapshot(from: first, accountQualifier: nil)
        }
        // Multiple accounts: merge all windows/balances/stats/signals/events.
        //
        // Each account's meters need a label of their own: the period layout
        // and the reset detector both key a window on provider, label, kind
        // and unit, so two "Daily quota" windows would collapse into one row
        // and one reset trail. The qualifier is an ordinal and never anything
        // from `accountIdentityText`. Window labels are stored in the App
        // Group cache the widget reads and in the CloudKit payload, and
        // `QuotaSnapshot` promises those never carry an email or a display
        // name. The ordinal follows the hashed identity rather than the row
        // order, which the reader sorts by payload length, a value that moves
        // as usage digits do; a label that swapped accounts between fetches
        // would read as a reset.
        let ordered = Self.orderedForLabelling(states)
        var allWindows: [QuotaWindow] = []
        var allBalances: [QuotaBalance] = []
        var allStats: [QuotaStat] = []
        var allSignals: [QuotaSignal] = []
        var allEvents: [UsageEvent] = []
        var planNames: [String] = []
        for (index, state) in ordered.enumerated() {
            let snap = makeSnapshot(from: state, accountQualifier: "account \(index + 1)")
            allWindows.append(contentsOf: snap.windows)
            allBalances.append(contentsOf: snap.balances)
            allStats.append(contentsOf: snap.stats)
            allSignals.append(contentsOf: snap.signals)
            allEvents.append(contentsOf: snap.events)
            if let pName = snap.planName, !planNames.contains(pName) {
                planNames.append(pName)
            }
        }
        return QuotaSnapshot(
            providerID: .devin,
            displayName: "Devin",
            planName: planNames.joined(separator: " / "),
            windows: allWindows,
            stats: allStats,
            balances: allBalances,
            signals: allSignals,
            events: allEvents,
            fetchState: .success,
            // Every account is read from the same `state.vscdb`, so they share
            // one cache timestamp. Reporting `Date()` here would have claimed
            // the merged reading was fresh — the single-account path above
            // already reports the editor's last write, and a snapshot that
            // carries a "reading is stale" signal must not also claim it was
            // just fetched.
            fetchedAt: states.compactMap(\.cachedAt).min() ?? Date(),
            // One reading covers every account in the cache, so its identity
            // is the set of them: an account signing in or out changes it,
            // which is what the reset detector needs to restart its trail.
            accountFingerprint: Self.accountFingerprint(for: states)
        )
    }

    /// The stable part of Devin's `"email - Display Name"` identity text,
    /// lowercased, as material for `ProviderAccountFingerprint`. The display
    /// name is left out so a renamed profile does not read as a different
    /// account. This is only ever hashed: the text itself goes into no label,
    /// signal, log line or stored field.
    private static func identityComponent(from accountIdentityText: String?) -> String? {
        guard let text = accountIdentityText?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            return nil
        }
        let address = text.components(separatedBy: " - ").first ?? text
        let normalized = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.isEmpty ? nil : normalized
    }

    /// The hashed identity of every account in `states`, in a fixed order so
    /// the same set of accounts always hashes the same way. Nil when none of
    /// them reports an identity.
    private static func accountFingerprint(for states: [DevinStateSnapshot]) -> String? {
        ProviderAccountFingerprint.make(
            providerID: .devin,
            components: states.compactMap { identityComponent(from: $0.planInfo.accountIdentityText) }.sorted()
        )
    }

    /// Accounts in the order their merged meters are numbered: by hashed
    /// identity, with accounts that report none last in the order they were
    /// read. Stable across fetches of the same account set, unlike the
    /// reader's payload-length ordering.
    private static func orderedForLabelling(_ states: [DevinStateSnapshot]) -> [DevinStateSnapshot] {
        states.enumerated()
            .map { (offset: $0.offset, state: $0.element, fingerprint: accountFingerprint(for: [$0.element])) }
            .sorted { lhs, rhs in
                switch (lhs.fingerprint, rhs.fingerprint) {
                case let (left?, right?) where left != right:
                    return left < right
                case (.some, .none):
                    return true
                case (.none, .some):
                    return false
                default:
                    return lhs.offset < rhs.offset
                }
            }
            .map { $0.state }
    }

    /// - Parameter accountQualifier: Set when several accounts share one
    ///   reading, to keep their meters apart ("account 2"); nil for a single
    ///   account, whose labels stay plain. Never derived from the account's
    ///   identity, see `mergeSnapshots`.
    private func makeSnapshot(from state: DevinStateSnapshot, accountQualifier: String?) -> QuotaSnapshot {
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
            // The cache reports tiny negative micro-balances; a negative
            // "balance" reads as credit the user does not have.
            let balance = max(0, Double(overageBalanceMicros) / 1_000_000.0)
            balances.append(
                QuotaBalance(
                    label: qualified("Extra usage balance"),
                    amount: balance,
                    unit: "$",
                    subtitle: "Extra usage balance",
                    resetDate: Date(timeIntervalSince1970: TimeInterval(planInfo.endTimestamp / 1000))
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

        if !expiredWindowLabels.isEmpty {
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

