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

private enum DevinLocalStateReader {
    static func loadCachedPlanInfo(customPath: URL? = nil, bookmarkData: Data? = nil) throws -> [DevinStateSnapshot] {
        print("[DevinLocalStateReader] Searching for state.vscdb...")

        // If we have bookmark data, resolve it first (this gives us sandbox access)
        if let bookmarkData = bookmarkData {
            print("[DevinLocalStateReader] Resolving security-scoped bookmark...")
            do {
                let resolvedURL = try resolveSecurityScopedURL(from: bookmarkData)
                print("[DevinLocalStateReader] Resolved bookmark to: \(resolvedURL.path)")

                // Start accessing the security-scoped resource
                let accessGranted = resolvedURL.startAccessingSecurityScopedResource()
                defer {
                    if accessGranted {
                        resolvedURL.stopAccessingSecurityScopedResource()
                        print("[DevinLocalStateReader] Stopped accessing security-scoped resource")
                    }
                }

                if accessGranted {
                    print("[DevinLocalStateReader] Security-scoped access granted")
                    let bookmarkLoadURL = resolvedDatabaseURL(
                        bookmarkURL: resolvedURL,
                        customPath: customPath
                    )
                    let states = try loadAllCachedPlanInfos(from: bookmarkLoadURL)
                    if !states.isEmpty {
                        print("[DevinLocalStateReader] Successfully loaded \(states.count) account(s) from bookmark")
                        return states
                    }
                } else {
                    print("[DevinLocalStateReader] Failed to get security-scoped access")
                }
            } catch {
                print("[DevinLocalStateReader] Failed to resolve bookmark: \(error)")
            }
        }

        // If user provided a custom path, try that next
        if let customPath = customPath {
            print("[DevinLocalStateReader] Trying user-provided path: \(customPath.path)")
            print("[DevinLocalStateReader] Exists: \(FileManager.default.fileExists(atPath: customPath.path))")
            print("[DevinLocalStateReader] Readable: \(FileManager.default.isReadableFile(atPath: customPath.path))")

            let states = try loadAllCachedPlanInfos(from: customPath)
            if !states.isEmpty {
                print("[DevinLocalStateReader] Successfully loaded \(states.count) account(s) from user-provided path")
                return states
            }
            print("[DevinLocalStateReader] Failed to load from user-provided path")
        }

        // There used to be an auto-discovery fallback here that reconstructed
        // the real home directory by stripping "/Library/Containers/" out of
        // NSHomeDirectory() and then opened Devin's state.vscdb directly.
        //
        // It could never work: the app is sandboxed, so the open failed every
        // time and the reader fell through to notConfigured anyway. What it did
        // leave behind was worse than useless — the reconstructed paths and the
        // "Library/Application Support/Devin/User/globalStorage/state.vscdb"
        // literals were compiled into the shipped binary, where anyone running
        // `strings` over it would find an app that says it only reads other
        // apps' state through a user-granted picker apparently probing for one
        // unconditionally. Dead code is not free when it contradicts the privacy
        // promise. Reading Devin's state now requires the bookmark or an
        // explicit path, both of which the user grants.
        print("[DevinLocalStateReader] No granted Devin state database; not configured")
        throw ProviderFetchError.notConfigured
    }

    private static func resolvedDatabaseURL(bookmarkURL: URL, customPath: URL?) -> URL {
        if isDirectory(bookmarkURL), let customPath {
            return customPath
        }
        return bookmarkURL
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return false
        }
        return isDirectory.boolValue
    }

    private static func loadAllCachedPlanInfos(from url: URL) throws -> [DevinStateSnapshot] {
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            print("[DevinLocalStateReader] File not readable: \(url.path)")
            return []
        }

        let cachedAt = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date

        var db: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil)
        guard result == SQLITE_OK, let db else {
            print("[DevinLocalStateReader] Failed to open DB: \(result)")
            if let db { sqlite3_close(db) }
            return []
        }
        defer { sqlite3_close(db) }

        // First try to get all per-user reactSettings entries (new Devin format)
        let reactQuery = """
        SELECT value FROM ItemTable
        WHERE key LIKE '%reactSettings.cachedPlanInfoData:user-%'
        ORDER BY LENGTH(value) DESC;
        """
        var snapshots = try decodeAllRows(db: db, query: reactQuery)
        if !snapshots.isEmpty {
            print("[DevinLocalStateReader] Found \(snapshots.count) reactSettings user account(s)")
            // Load shared local metadata once
            let localMetadata = try loadLocalMetadata(from: db)
            return snapshots.map { DevinStateSnapshot(planInfo: $0, localMetadata: localMetadata, cachedAt: cachedAt) }
        }

        // Fallback: try legacy keys
        let legacyQuery = """
        SELECT value FROM ItemTable 
        WHERE key IN ('devin.settings.cachedPlanInfo', 'windsurf.settings.cachedPlanInfo', 'codeium.settings.cachedPlanInfo', 'cachedPlanInfo')
        OR key LIKE '%PlanInfo%' 
        ORDER BY CASE 
            WHEN key LIKE 'devin.%' THEN 1 
            WHEN key LIKE 'windsurf.%' THEN 2 
            WHEN key LIKE 'codeium.%' THEN 3 
            ELSE 4 
        END
        LIMIT 1;
        """
        snapshots = try decodeAllRows(db: db, query: legacyQuery)
        if !snapshots.isEmpty {
            let localMetadata = try loadLocalMetadata(from: db)
            return snapshots.map { DevinStateSnapshot(planInfo: $0, localMetadata: localMetadata, cachedAt: cachedAt) }
        }

        print("[DevinLocalStateReader] No plan info rows found")
        return []
    }

    private static func decodeAllRows(db: OpaquePointer, query: String) throws -> [DevinCachedPlanInfo] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK, let statement else {
            print("[DevinLocalStateReader] Failed to prepare statement")
            return []
        }
        defer { sqlite3_finalize(statement) }

        var results: [DevinCachedPlanInfo] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let textPointer = sqlite3_column_text(statement, 0) else {
                print("[DevinLocalStateReader] No text in column, skipping row")
                continue
            }
            let jsonString = String(cString: textPointer)
            // The row carries the account's email and display name, so only
            // its size is logged, never its contents.
            print("[DevinLocalStateReader] Got JSON row (\(jsonString.utf8.count) bytes)")

            guard let data = jsonString.data(using: .utf8) else {
                print("[DevinLocalStateReader] Failed to convert to data, skipping row")
                continue
            }
            do {
                let planInfo = try JSONDecoder().decode(DevinCachedPlanInfo.self, from: data)
                print("[DevinLocalStateReader] Successfully decoded plan: \(planInfo.planName) (account identity \(planInfo.accountIdentityText == nil ? "absent" : "present"))")
                results.append(planInfo)
            } catch {
                print("[DevinLocalStateReader] JSON decode error for row: \(error)")
            }
        }
        return results
    }

    private static func loadLocalMetadata(from db: OpaquePointer) throws -> DevinLocalMetadata {
        let spaceMetadata = try loadJSONDictionary(from: db, keys: ["devinSpace.metadata", "windsurfSpace.metadata"])
        let resourceToSpace = try loadJSONObject(from: db, keys: ["devinSpace.resourceToSpace", "windsurfSpace.resourceToSpace"])
        let lastSessionDate = try loadDate(from: db, key: "telemetry.lastSessionDate")

        let latestSpaceAccessDate = spaceMetadata?.values
            .compactMap { $0["lastAccessed"] as? Double }
            .map { Date(timeIntervalSince1970: $0 / 1000) }
            .max()

        return DevinLocalMetadata(
            spaceCount: spaceMetadata?.count,
            resourceLinkCount: resourceToSpace?.count,
            latestSpaceAccessDate: latestSpaceAccessDate,
            lastSessionDate: lastSessionDate
        )
    }

    private static func loadJSONObject(from db: OpaquePointer, keys: [String]) throws -> [String: Any]? {
        guard let text = try loadTextValue(from: db, keys: keys),
              let data = text.data(using: .utf8),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object
    }

    private static func loadJSONDictionary(from db: OpaquePointer, keys: [String]) throws -> [String: [String: Any]]? {
        guard let object = try loadJSONObject(from: db, keys: keys) else {
            return nil
        }

        var result: [String: [String: Any]] = [:]
        for (key, value) in object {
            if let nested = value as? [String: Any] {
                result[key] = nested
            }
        }
        return result
    }

    private static func loadTextValue(from db: OpaquePointer, key: String) throws -> String? {
        return try loadTextValue(from: db, keys: [key])
    }

    private static func loadTextValue(from db: OpaquePointer, keys: [String]) throws -> String? {
        let placeholders = keys.map { _ in "?" }.joined(separator: ", ")
        let caseClauses = keys.enumerated().map { "WHEN key = ? THEN \($0.offset)" }.joined(separator: " ")
        let query = "SELECT value FROM ItemTable WHERE key IN (\(placeholders)) ORDER BY CASE \(caseClauses) ELSE \(keys.count) END LIMIT 1;"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw ProviderFetchError.parsingError("Failed to prepare Devin metadata query.")
        }
        defer { sqlite3_finalize(statement) }

        let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        var bindIndex: Int32 = 1
        
        // Bind for the IN clause
        for key in keys {
            _ = key.withCString { cString in
                sqlite3_bind_text(statement, bindIndex, cString, -1, transientDestructor)
            }
            bindIndex += 1
        }
        
        // Bind for the ORDER BY CASE clause
        for key in keys {
            _ = key.withCString { cString in
                sqlite3_bind_text(statement, bindIndex, cString, -1, transientDestructor)
            }
            bindIndex += 1
        }

        guard sqlite3_step(statement) == SQLITE_ROW else {
            return nil
        }

        guard let textPointer = sqlite3_column_text(statement, 0) else {
            return nil
        }

        return String(cString: textPointer)
    }

    private static func loadDate(from db: OpaquePointer, key: String) throws -> Date? {
        guard let text = try loadTextValue(from: db, key: key)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            return nil
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: text)
    }

    private static func resolveSecurityScopedURL(from bookmarkData: Data) throws -> URL {
        #if os(macOS)
        var isStale = false
        return try URL(
            resolvingBookmarkData: bookmarkData,
            options: .withSecurityScope,
            bookmarkDataIsStale: &isStale
        )
        #else
        throw ProviderFetchError.notConfigured
        #endif
    }
}

private struct DevinCachedPlanInfo: Decodable {
    let planName: String
    let startTimestamp: Int
    let endTimestamp: Int
    let usage: DevinUsageSummary?
    let quotaUsage: DevinQuotaUsage?
    let hasBillingWritePermissions: Bool?
    let gracePeriodStatus: Int?
    let teamsTier: Int?
    let hideDailyQuota: Bool
    let hideWeeklyQuota: Bool
    let accountIdentityText: String?

    enum CodingKeys: String, CodingKey {
        case planName
        case startTimestamp
        case endTimestamp
        case usage
        case quotaUsage
        case hasBillingWritePermissions
        case gracePeriodStatus
        case teamsTier
        case hideDailyQuota
        case hideWeeklyQuota
        case accountIdentityText
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        planName = (try? container.decodeIfPresent(String.self, forKey: .planName)) ?? "Unknown"
        startTimestamp = (try? container.decodeIfPresent(Int.self, forKey: .startTimestamp)) ?? 0
        endTimestamp = (try? container.decodeIfPresent(Int.self, forKey: .endTimestamp)) ?? 0
        hasBillingWritePermissions = try? container.decodeIfPresent(Bool.self, forKey: .hasBillingWritePermissions)
        gracePeriodStatus = try? container.decodeIfPresent(Int.self, forKey: .gracePeriodStatus)
        teamsTier = try? container.decodeIfPresent(Int.self, forKey: .teamsTier)
        accountIdentityText = try? container.decodeIfPresent(String.self, forKey: .accountIdentityText)
        hideDailyQuota = (try? container.decodeIfPresent(Bool.self, forKey: .hideDailyQuota)) ?? false
        hideWeeklyQuota = (try? container.decodeIfPresent(Bool.self, forKey: .hideWeeklyQuota)) ?? false
        
        if let qUsage = try? container.decodeIfPresent(DevinQuotaUsage.self, forKey: .quotaUsage) {
            quotaUsage = qUsage
        } else {
            quotaUsage = try? DevinQuotaUsage(from: decoder)
        }
        
        if let u = try? container.decodeIfPresent(DevinUsageSummary.self, forKey: .usage) {
            usage = u
        } else {
            usage = try? DevinUsageSummary(from: decoder)
        }
    }
}

private struct DevinStateSnapshot {
    let planInfo: DevinCachedPlanInfo
    let localMetadata: DevinLocalMetadata?
    /// When the editor last wrote `state.vscdb`. Only the Devin/Windsurf
    /// editor refreshes this cache — on launch, and when its settings panel is
    /// reopened — so this, not the read time, is how fresh the numbers are.
    let cachedAt: Date?

    init(
        planInfo: DevinCachedPlanInfo,
        localMetadata: DevinLocalMetadata?,
        cachedAt: Date? = nil
    ) {
        self.planInfo = planInfo
        self.localMetadata = localMetadata
        self.cachedAt = cachedAt
    }
}

private struct DevinLocalMetadata {
    let spaceCount: Int?
    let resourceLinkCount: Int?
    let latestSpaceAccessDate: Date?
    let lastSessionDate: Date?
}

private struct DevinUsageSummary: Decodable {
    let duration: Int
    let messages: Int
    let flowActions: Int
    let flexCredits: Int
    let usedMessages: Int
    let usedFlowActions: Int
    let usedFlexCredits: Int
    let remainingMessages: Int?
    let remainingFlowActions: Int?
    let remainingFlexCredits: Int?
}

private struct DevinQuotaUsage: Decodable {
    let dailyRemainingPercent: Int?
    let weeklyRemainingPercent: Int?
    let overageBalanceMicros: Int?
    let dailyResetAtUnix: Int?
    let weeklyResetAtUnix: Int?

    enum CodingKeys: String, CodingKey {
        case dailyRemainingPercent = "dailyRemainingPercent"
        case weeklyRemainingPercent = "weeklyRemainingPercent"
        case overageBalanceMicros = "overageBalanceMicros"
        case dailyResetAtUnix = "dailyResetAtUnix"
        case weeklyResetAtUnix = "weeklyResetAtUnix"
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        
        // Try camelCase first, fallback to snake_case equivalent manually if needed
        // (If the JSON happens to use snake_case keys in newer builds)
        if let val = try? container.decodeIfPresent(Int.self, forKey: .dailyRemainingPercent) { dailyRemainingPercent = val }
        else {
            let dynamic = try decoder.container(keyedBy: DynamicKey.self)
            dailyRemainingPercent = try dynamic.decodeIfPresent(Int.self, forKey: DynamicKey(stringValue: "daily_remaining_percent")!)
        }
        
        if let val = try? container.decodeIfPresent(Int.self, forKey: .weeklyRemainingPercent) { weeklyRemainingPercent = val }
        else {
            let dynamic = try decoder.container(keyedBy: DynamicKey.self)
            weeklyRemainingPercent = try dynamic.decodeIfPresent(Int.self, forKey: DynamicKey(stringValue: "weekly_remaining_percent")!)
        }
        
        if let val = try? container.decodeIfPresent(Int.self, forKey: .overageBalanceMicros) { overageBalanceMicros = val }
        else {
            let dynamic = try decoder.container(keyedBy: DynamicKey.self)
            overageBalanceMicros = try dynamic.decodeIfPresent(Int.self, forKey: DynamicKey(stringValue: "overage_balance_micros")!)
        }
        
        if let val = try? container.decodeIfPresent(Int.self, forKey: .dailyResetAtUnix) { dailyResetAtUnix = val }
        else {
            let dynamic = try decoder.container(keyedBy: DynamicKey.self)
            dailyResetAtUnix = try dynamic.decodeIfPresent(Int.self, forKey: DynamicKey(stringValue: "daily_reset_at_unix")!)
        }
        
        if let val = try? container.decodeIfPresent(Int.self, forKey: .weeklyResetAtUnix) { weeklyResetAtUnix = val }
        else {
            let dynamic = try decoder.container(keyedBy: DynamicKey.self)
            weeklyResetAtUnix = try dynamic.decodeIfPresent(Int.self, forKey: DynamicKey(stringValue: "weekly_reset_at_unix")!)
        }
    }
}

private struct DynamicKey: CodingKey {
    var stringValue: String
    init?(stringValue: String) { self.stringValue = stringValue }
    var intValue: Int? { return nil }
    init?(intValue: Int) { return nil }
}

struct CursorLocalStateSnapshot {
    let accessToken: String?
    let cachedEmail: String?
    let membershipType: String?
    let signUpType: String?
    let authSubject: String?
    let sessionExpiry: Date?
    let uniqueCursorUserID: String?
    let aiTrackingDayCount30d: Int
    let composerSuggestedLines30d: Int
    let composerAcceptedLines30d: Int
    let tabSuggestedLines30d: Int
    let tabAcceptedLines30d: Int
    let dailyStats: [CursorDailyStat]
    let recentCommit: CursorRecentCommitMetadata?
}

struct CursorDailyStat {
    let date: Date
    let tabSuggestedLines: Int
    let tabAcceptedLines: Int
    let composerSuggestedLines: Int
    let composerAcceptedLines: Int

    var numRequests: Double {
        Double(tabSuggestedLines + composerSuggestedLines)
    }

    init?(json: [String: Any]) {
        guard let rawDate = json["date"] as? String else { return nil }
        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "yyyy-MM-dd"
        guard let date = formatter.date(from: rawDate) else { return nil }

        self.date = date
        self.tabSuggestedLines = CursorRecentCommitMetadata.intValue(json["tabSuggestedLines"])
        self.tabAcceptedLines = CursorRecentCommitMetadata.intValue(json["tabAcceptedLines"])
        self.composerSuggestedLines = CursorRecentCommitMetadata.intValue(json["composerSuggestedLines"])
        self.composerAcceptedLines = CursorRecentCommitMetadata.intValue(json["composerAcceptedLines"])
    }
}

struct CursorRecentCommitMetadata {
    let aiPercentage: Double?

    init?(json: [String: Any]) {
        self.aiPercentage = CursorRecentCommitMetadata.doubleValue(json["aiPercentage"])
        if aiPercentage == nil {
            return nil
        }
    }

    static func intValue(_ value: Any?) -> Int {
        if let value = value as? Int { return value }
        if let value = value as? Double { return Int(value) }
        if let value = value as? NSNumber { return value.intValue }
        if let value = value as? String, let parsed = Int(value) { return parsed }
        return 0
    }

    static func doubleValue(_ value: Any?) -> Double? {
        if let value = value as? Double { return value }
        if let value = value as? Int { return Double(value) }
        if let value = value as? NSNumber { return value.doubleValue }
        if let value = value as? String { return Double(value) }
        return nil
    }
}

