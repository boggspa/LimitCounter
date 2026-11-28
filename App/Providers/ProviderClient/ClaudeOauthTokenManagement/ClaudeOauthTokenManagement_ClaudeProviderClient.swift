import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif

// MARK: - Claude OAuth Token Management

/// Resolved Claude subscription tier, preferably derived from the live OAuth
/// profile and backed by the mirrored keychain metadata when profile lookup
/// is unavailable.
// MARK: - ClaudeProviderClient

public struct ClaudeProviderClient: UserInitiatedProviderClient, AccountScopedProviderClient {
    public let providerID: ProviderID = .claude

    private let fileManager: FileManager
    private let apiUsageLane: APIUsageReportLane
    private let subscriptionWaitSeconds: TimeInterval
    private let subscriptionFetcher: ((ProviderCredential?, ProviderAccountKey, Bool) async throws -> QuotaSnapshot)?

    public init(fileManager: FileManager = .default) {
        self.init(fileManager: fileManager, apiUsageLane: .shared)
    }

    init(
        fileManager: FileManager = .default,
        apiUsageLane: APIUsageReportLane,
        subscriptionWaitSeconds: TimeInterval = 12,
        subscriptionFetcher: ((ProviderCredential?, ProviderAccountKey, Bool) async throws -> QuotaSnapshot)? = nil
    ) {
        self.fileManager = fileManager
        self.apiUsageLane = apiUsageLane
        self.subscriptionWaitSeconds = subscriptionWaitSeconds
        self.subscriptionFetcher = subscriptionFetcher
    }

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        try await fetchSnapshot(credentials: credentials, userInitiated: false)
    }

    public func fetchSnapshot(
        credentials: ProviderCredential?,
        userInitiated: Bool
    ) async throws -> QuotaSnapshot {
        try await fetchSnapshot(credentials: credentials, account: .primary(.claude), userInitiated: userInitiated)
    }

    public func fetchSnapshot(
        credentials: ProviderCredential?,
        account: ProviderAccountKey,
        userInitiated: Bool
    ) async throws -> QuotaSnapshot {
        // Console reporting must run even when Claude Code is signed out or
        // its subscription read fails. Both sources start independently.
        async let apiReport = apiUsageLane.report(for: .anthropic, credentials: credentials, userInitiated: userInitiated)
        do {
            let snapshot: QuotaSnapshot
            if APIUsageCredentialField.adminKey(for: .anthropic, in: credentials) != nil {
                snapshot = try await subscriptionSnapshotWithinBudget(credentials: credentials, account: account, userInitiated: userInitiated).get()
            } else {
                snapshot = try await fetchAccountSnapshot(credentials: credentials, account: account, userInitiated: userInitiated)
            }
            return await snapshot.withAPIUsage(apiReport)
        } catch {
            guard let report = await apiReport else { throw error }
            let cached = ClaudeOAuthResponseCache.forAccount(account).staleFallback()
            return QuotaSnapshot(
                providerID: .claude, displayName: "Claude Code", planName: cached?.planName ?? "Console API",
                windows: cached?.windows ?? [], stats: cached?.stats ?? [], balances: cached?.balances ?? [],
                signals: [QuotaSignal(kind: .unexpectedRecovery, title: "Claude Code usage unavailable",
                                      message: error.localizedDescription, severity: .warning,
                                      announcementEligible: false)],
                events: cached?.events ?? [],
                fetchState: report.amount != nil ? .success : .error,
                fetchedAt: cached?.fetchedAt ?? report.fetchedAt,
                accountSlot: account.slot,
                accountFingerprint: cached?.accountFingerprint
            ).withAPIUsage(report)
        }
    }

    private func subscriptionSnapshotWithinBudget(
        credentials: ProviderCredential?, account: ProviderAccountKey, userInitiated: Bool
    ) async -> Result<QuotaSnapshot, Error> {
        await withCheckedContinuation { continuation in
            let state = ClaudeTimeoutRaceState<Result<QuotaSnapshot, Error>>(continuation)
            let fetchTask = Task {
                do {
                    let snapshot: QuotaSnapshot
                    if let subscriptionFetcher {
                        snapshot = try await subscriptionFetcher(credentials, account, userInitiated)
                    } else {
                        snapshot = try await fetchAccountSnapshot(credentials: credentials, account: account, userInitiated: userInitiated)
                    }
                    _ = state.resume(with: .success(snapshot))
                } catch {
                    _ = state.resume(with: .failure(error))
                }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, subscriptionWaitSeconds) * 1_000_000_000))
                if state.resume(with: .failure(ProviderFetchError.networkError(underlying: URLError(.timedOut)))) {
                    fetchTask.cancel()
                }
            }
        }
    }

    private func fetchAccountSnapshot(
        credentials: ProviderCredential?,
        account: ProviderAccountKey,
        userInitiated: Bool
    ) async throws -> QuotaSnapshot {
        let context = ClaudeAccountContext(account: account, credentials: credentials)
        // Resolution order:
        //   1. Token typed/pasted in Settings (always honored as-is)
        //   2. Our cached copy of Claude Code's OAuth token, while it is fresh
        //      and the CLI has not rewritten its item since we copied it
        //   3. A re-read of Claude Code's keychain item (silent in background)
        //   4. ~/.claude/.oauth_token file (headless / CI installs)
        let storedToken = credentials?.normalizedAccessToken
        let manualToken = storedToken?.hasPrefix("sk-ant-admin") == true ? nil : storedToken
        let claudeCodeKeychainFallbackEnabled = ClaudeOAuthCredentialPolicy.isClaudeCodeKeychainFallbackEnabled(in: credentials)
        let claudeCodeReadBudget = ClaudeOAuthCredentialPolicy.makeClaudeCodeKeychainReadBudget(
            enabled: claudeCodeKeychainFallbackEnabled,
            userInitiated: userInitiated
        )
        var oauthToken = manualToken
        var tokenAllowsKeychainRecovery = false
        var tokenAllowsKeychainPlanLookup = false
        var requiresUserInitiatedKeychainRecovery = false
        var requiresKeychainReapproval = false

        if oauthToken == nil {
            // An explicit refresh is the user asking us to try properly, so
            // it lifts the throttle that spaces out background reads.
            if userInitiated {
                await context.tokenManager.resetReadThrottle()
            }
            let resolution = await context.tokenManager.currentAccessTokenFromKeychain(
                readBudget: claudeCodeReadBudget,
                store: context.keychainStore
            )
            switch resolution {
            case .token(let token):
                oauthToken = token
            case .requiresUserInitiatedRecovery:
                requiresUserInitiatedKeychainRecovery = true
            case .requiresKeychainReapproval:
                requiresKeychainReapproval = true
            case .unavailable:
                break
            }
            // Recovering from a rejected token means reading Claude Code's
            // item again, so it needs the same opt-in the first read did.
            tokenAllowsKeychainRecovery = oauthToken != nil && claudeCodeReadBudget != nil
            tokenAllowsKeychainPlanLookup = oauthToken != nil
        }
        if oauthToken == nil {
            oauthToken = Self.autoDetectedOAuthTokenFile(configDir: context.configDir)
        }
        if oauthToken == nil, requiresUserInitiatedKeychainRecovery {
            let renew = context.renewCommand
            let message = userInitiated
                ? "No usable Claude Code sign-in for this account. Run `\(renew)`, then refresh again. If it says you are signed out, start `\(context.cliCommand)` and use /login."
                : "Claude Code's sign-in for this account has expired, and only its CLI can renew it. Run `\(renew)` (it uses no quota), then refresh."
            throw ProviderFetchError.credentialExpired(message)
        }
        if oauthToken == nil, requiresKeychainReapproval {
            // Background refreshes never put up the macOS dialog, so when a
            // renewal has dropped this app from the item's grant the user has
            // to ask for it once more, from a refresh that is allowed to ask.
            throw ProviderFetchError.credentialExpired(
                "Claude Code renewed its sign-in, and macOS wants you to approve Limit Counter's access to the new Keychain item. Click Refresh and choose Always Allow."
            )
        }
        if let token = oauthToken, !token.isEmpty {
            // 1) Serve fresh cached snapshot if we hit the endpoint very recently.
            if let cached = context.cache.fresh() {
                print("[ClaudeProvider] Serving cached OAuth snapshot (fresh)")
                // Do not re-store cache hits here. The dashboard can refresh
                // every 15-60s; renewing the cache on read would keep old
                // OAuth meter values alive indefinitely.
                return cached
            }
            if context.cache.isBackingOff() {
                throw ProviderFetchError.rateLimited
            }
            print("[ClaudeProvider] OAuth token found — fetching live quota")
            do {
                return try await fetchOAuthSnapshotAndMerge(
                    context: context,
                    token: token,
                    credentials: credentials,
                    allowKeychainPlanLookup: tokenAllowsKeychainPlanLookup
                )
            } catch let error as ProviderFetchError {
                var effectiveError = error
                if tokenAllowsKeychainRecovery,
                   error.shouldRecoverClaudeOAuthFromKeychain,
                   let recoveredToken = await context.tokenManager.accessTokenAfterOAuthFailure(
                    rejectedToken: token,
                    reason: "OAuth usage fetch failed (\(error.localizedDescription))",
                    readBudget: claudeCodeReadBudget,
                       store: context.keychainStore
                   ) {
                    do {
                        return try await fetchOAuthSnapshotAndMerge(
                            context: context,
                            token: recoveredToken,
                            credentials: credentials,
                            allowKeychainPlanLookup: true
                        )
                    } catch let retryError as ProviderFetchError {
                        print("[ClaudeProvider] Claude Code keychain recovery retry failed (\(retryError.localizedDescription))")
                        effectiveError = retryError
                    }
                }

                if case .invalidCredential = effectiveError {
                    throw ProviderFetchError.credentialExpired(
                        "Claude Code's session for this account expired, and only its CLI renews it. Run `\(context.renewCommand)` (it uses no quota), then refresh manually (the first refresh may ask you to authorize Keychain access)."
                    )
                }
                if let stale = context.cache.staleFallback() {
                    print("[ClaudeProvider] OAuth fetch failure (\(effectiveError)) — serving last successful OAuth snapshot to preserve meters")
                    let events = await eventsForOAuthEnrichment(context: context, credentials: credentials)
                    let agbenchEvents = claudeTaskWraithEvents(account: context.account)
                    return mergeEvents(
                into: stale,
                events: ClaudeHeatmapEventHistory.mergingAGBench(agbenchEvents, into: events)
            )
                }

                if let localSnapshot = await loadLocalSnapshotIfAvailable(
                    context: context,
                    credentials: credentials,
                    context: "OAuth fetch failure (\(effectiveError.localizedDescription))"
                ) {
                    print("[ClaudeProvider] OAuth fetch failed and no cached OAuth snapshot available; falling back to local Claude transcript snapshot")
                    return localSnapshot
                }

                throw effectiveError
            }
        }

        if let stale = context.cache.staleFallback() {
            print("[ClaudeProvider] OAuth token unavailable — serving last successful OAuth snapshot to preserve meters")
            let events = await eventsForOAuthEnrichment(context: context, credentials: credentials)
            let agbenchEvents = claudeTaskWraithEvents(account: context.account)
            return mergeEvents(
                into: stale,
                events: ClaudeHeatmapEventHistory.mergingAGBench(agbenchEvents, into: events)
            )
        }

        // Fall back to local JSONL transcript parsing.
        let localSnapshot = try await loadLocalSnapshot(context: context, credentials: credentials, qos: .userInitiated)
        // Inject AGBench events here too so the local fallback path is
        // symmetric with the OAuth path above.
        let agbenchEvents = claudeTaskWraithEvents(account: context.account)
        guard !agbenchEvents.isEmpty else { return localSnapshot }
        return mergeEvents(
            into: localSnapshot,
            events: ClaudeHeatmapEventHistory.mergingAGBench(agbenchEvents, into: localSnapshot.events)
        )
    }

    private func fetchOAuthSnapshotAndMerge(
        context: ClaudeAccountContext,
        token: String,
        credentials: ProviderCredential?,
        allowKeychainPlanLookup: Bool
    ) async throws -> QuotaSnapshot {
        let oauthSnapshot = try await fetchOAuthQuota(
            context: context,
            token: token,
            allowKeychainPlanLookup: allowKeychainPlanLookup
        )
        // Seed the source-aware fallback immediately. Local transcript scans
        // can be slow on large histories and must never make a successful
        // quota response disappear if the coordinator timeout wins the race.
        let immediatelyCached = mergeEvents(
            into: oauthSnapshot,
            events: previousClaudeEvents(account: context.account)
        )
        context.cache.store(immediatelyCached)

        // Augment OAuth quota meters with locally-captured 2-hour buckets so
        // the activity heatmap still shows Claude usage even when the OAuth
        // path has no per-event data.
        let events = await eventsForOAuthEnrichment(context: context, credentials: credentials)
        // Plus AGBench's unified usage.json for any Claude runs driven
        // through TaskWraith. No-op without the bookmark.
        let agbenchEvents = claudeTaskWraithEvents(account: context.account)
        let merged = mergeEvents(
            into: oauthSnapshot,
            events: ClaudeHeatmapEventHistory.mergingAGBench(agbenchEvents, into: events)
        )
        context.cache.store(merged)
        return merged
    }

    private func loadLocalSnapshot(
        context: ClaudeAccountContext,
        credentials: ProviderCredential?,
        qos: DispatchQoS.QoSClass
    ) async throws -> QuotaSnapshot {
        let rootURL = resolvedClaudeRootURL(credentials: credentials)
        let bookmarkData = claudeBookmarkData(from: credentials)
        let reader = ClaudeCodeLocalStateReader(fileManager: fileManager)

        print("[ClaudeProvider] Reading local Claude Code logs from: \(rootURL.path)")
        let rawSnapshot: QuotaSnapshot = try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: qos).async {
                var accessURL = rootURL
                var didStartAccessing = false

                if let bookmarkData,
                   let bookmarkedURL = Self.resolvedSecurityScopedURL(from: bookmarkData) {
                    accessURL = bookmarkedURL
                    didStartAccessing = accessURL.startAccessingSecurityScopedResource()
                    print("[ClaudeProvider] Using security-scoped bookmark: \(accessURL.path)")
                }

                defer {
                    if didStartAccessing {
                        accessURL.stopAccessingSecurityScopedResource()
                    }
                }

                do {
                    continuation.resume(returning: try reader.loadSnapshot(rootURL: accessURL))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }

        let events = ClaudeHeatmapEventHistory.merged(
            current: rawSnapshot.events,
            previous: previousClaudeEvents(account: context.account)
        )
        return rawSnapshot.withEvents(events)
    }

    private func loadLocalSnapshotIfAvailable(
        context: ClaudeAccountContext,
        credentials: ProviderCredential?,
        context reason: String
    ) async -> QuotaSnapshot? {
        do {
            let snapshot = try await loadLocalSnapshot(context: context, credentials: credentials, qos: .utility)
            logLocalSnapshotOutcome(snapshot, context: reason)
            return snapshot
        } catch {
            print("[ClaudeProvider] Local scan FAILED during \(reason) (\(error.localizedDescription))")
            return nil
        }
    }

    /// Best-effort local JSONL event extraction. Returns 2-hour bucketed
    /// `UsageEvent`s seen in `~/.claude/projects/**` so the activity heatmap
    /// still shows Claude even when the OAuth path supplies the quota meters.
    /// Returns `[]` for any error (no bookmark, no transcripts, sandbox denial).
    private func loadLocalEvents(context: ClaudeAccountContext, credentials: ProviderCredential?) async -> [UsageEvent] {
        guard let snapshot = await loadLocalSnapshotIfAvailable(context: context, credentials: credentials, context: "OAuth enrichment") else {
            return []
        }
        return snapshot.events
    }

    /// TaskWraith's usage file does not say which account ran, so its runs belong to the
    /// primary account alone rather than repeating on every account's card.
    private func claudeTaskWraithEvents(account: ProviderAccountKey) -> [UsageEvent] {
        account.isPrimary ? AGBenchUsageReader.loadEvents(forProviderKey: "claude") : []
    }

    private func eventsForOAuthEnrichment(context: ClaudeAccountContext, credentials: ProviderCredential?) async -> [UsageEvent] {
        // Keep local enrichment comfortably inside SyncCoordinator's 15s
        // provider timeout. Long scans continue in the background and persist
        // their buckets for the next refresh, so quota availability never
        // depends on transcript size.
        if let localEvents = await loadLocalEventsWithinTimeout(
            context: context,
            credentials: credentials,
            timeoutSeconds: 4
        ), !localEvents.isEmpty {
            return localEvents
        }

        let previousEvents = previousClaudeEvents(account: context.account)
        if !previousEvents.isEmpty {
            print("[ClaudeProvider] Reusing \(previousEvents.count) previous Claude heatmap buckets for live OAuth snapshot")
        }
        return previousEvents
    }

    private func loadLocalEventsWithinTimeout(
        context: ClaudeAccountContext,
        credentials: ProviderCredential?,
        timeoutSeconds: TimeInterval
    ) async -> [UsageEvent]? {
        if let cached = await context.scanCoordinator.cachedEvents(maxAge: 5 * 60) {
            print("[ClaudeProvider] Reusing \(cached.count) locally-scanned Claude heatmap buckets")
            return cached
        }

        guard let loadTask = await context.scanCoordinator.startIfIdle({
            await loadLocalEvents(context: context, credentials: credentials)
        }) else {
            print("[ClaudeProvider] Local heatmap enrichment scan already in progress; reusing previous Claude heatmap buckets")
            return nil
        }

        return await withCheckedContinuation { continuation in
            let state = ClaudeTimeoutRaceState<[UsageEvent]?>(continuation)
            Task {
                let events = await loadTask.value
                // If the timeout won the race we still finish the scan
                // and persist its results so the NEXT fetch sees fresh
                // buckets rather than reusing the same stale cache
                // forever. The current fetch already returned with the
                // cached fallback, but the heatmap will catch up on the
                // next refresh.
                if !state.resume(with: events) {
                    if !events.isEmpty {
                        persistLateClaudeScan(context: context, events: events)
                    }
                }
            }

            Task {
                let nanoseconds = UInt64(max(0, timeoutSeconds) * 1_000_000_000)
                try? await Task.sleep(nanoseconds: nanoseconds)
                if state.resume(with: nil) {
                    print("[ClaudeProvider] Local heatmap enrichment timed out after \(timeoutSeconds.compactString)s; scan will finish in background and persist for the next fetch")
                    // Do NOT cancel the load task — let it finish so its
                    // events get persisted for the next refresh.
                }
            }
        }
    }

    /// Updates the persisted Claude snapshot with freshly-scanned events
    /// when a scan finishes after the OAuth fetch already returned with
    /// cached fallback buckets. The card meters were already correct
    /// (they come from the live OAuth response); only the heatmap events
    /// need to be refreshed.
    private func persistLateClaudeScan(context: ClaudeAccountContext, events: [UsageEvent]) {
        let store = QuotaSnapshotStore.shared
        guard let existing = store.snapshot(for: context.account) else {
            return
        }
        store.upsert(existing.withEvents(events))
        print("[ClaudeProvider] Persisted \(events.count) late-arriving Claude heatmap buckets for next refresh")
    }

    private func logLocalSnapshotOutcome(_ snapshot: QuotaSnapshot, context: String) {
        if snapshot.events.isEmpty {
            print("[ClaudeProvider] Local scan during \(context) produced 0 heatmap buckets")
        } else {
            let oldest = snapshot.events.map(\.timestamp).min().map { String(describing: $0) } ?? "<unknown>"
            let newest = snapshot.events.map(\.timestamp).max().map { String(describing: $0) } ?? "<unknown>"
            print("[ClaudeProvider] Local scan during \(context) produced \(snapshot.events.count) heatmap buckets (oldest=\(oldest) newest=\(newest))")
        }
    }

    private func previousClaudeEvents(account: ProviderAccountKey, lookbackDays: Int = ClaudeHeatmapEventBucketer.defaultRetentionDays) -> [UsageEvent] {
        let horizon = Date().addingTimeInterval(-Double(lookbackDays) * 24 * 60 * 60)
        return QuotaSnapshotStore.shared.loadSnapshots()
            .first { $0.accountKey == account && $0.fetchState == .success }?
            .events
            // Buckets only. Older builds appended raw per-run `.message` events
            // here on every refresh, so a persisted list can still hold tens of
            // thousands of duplicates; re-reading them would carry that
            // inflation forward for ever. Buckets are keyed by wall-clock start,
            // so they survive the round trip without accumulating.
            .filter { $0.type == .bucket && $0.timestamp >= horizon } ?? []
    }

    /// Returns a copy of `snapshot` with `events` attached. All other fields
    /// preserved verbatim. Used to graft local-disk activity events onto the
    /// server-provided OAuth quota snapshot.
    private func mergeEvents(into snapshot: QuotaSnapshot, events: [UsageEvent]) -> QuotaSnapshot {
        guard !events.isEmpty else { return snapshot }
        // `withEvents` carries the account fields; a field-by-field copy here
        // would silently file a secondary account's reading under the primary.
        return snapshot.withEvents(events)
    }

    // Claude rebuilds bounded heatmap buckets from local transcripts on each
    // successful scan, so it does not use the raw-event history merge above.

    private func resolvedClaudeRootURL(credentials: ProviderCredential?) -> URL {
        if let customPath = credentials?.normalizedCustomEndpoint, !customPath.isEmpty {
            return URL(fileURLWithPath: customPath)
        }

        let homePath = NSHomeDirectory()
        let realHomePath: String
        if let containerRange = homePath.range(of: "/Library/Containers/") {
            realHomePath = String(homePath[..<containerRange.lowerBound])
        } else {
            realHomePath = homePath
        }
        return URL(fileURLWithPath: realHomePath).appendingPathComponent(".claude")
    }

    private func claudeBookmarkData(from credentials: ProviderCredential?) -> Data? {
        guard let encoded = credentials?.extraFields?["bookmarkData"],
              let data = Data(base64Encoded: encoded) else {
            return nil
        }

        return data
    }

    private static func resolvedSecurityScopedURL(from bookmarkData: Data) -> URL? {
        var isStale = false
        #if os(macOS)
        let options: URL.BookmarkResolutionOptions = [.withSecurityScope]
        #else
        let options: URL.BookmarkResolutionOptions = []
        #endif
        return try? URL(
            resolvingBookmarkData: bookmarkData,
            options: options,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
    }

    /// Plain-text token file fallback used in headless / CI setups where
    /// `claude auth login --claudeai` is impractical. Keychain-based lookup
    /// and read-only Claude Code recovery are handled by
    /// `ClaudeOAuthTokenManager`.
    private static func autoDetectedOAuthTokenFile(configDir accountConfigDir: String?) -> String? {
        let homePath = NSHomeDirectory()
        let realHome: String
        if let r = homePath.range(of: "/Library/Containers/") {
            realHome = String(homePath[..<r.lowerBound])
        } else {
            realHome = homePath
        }
        let configDir = accountConfigDir
            ?? ProcessInfo.processInfo.environment["CLAUDE_CONFIG_DIR"]
            ?? (realHome + "/.claude")
        guard let raw = try? String(contentsOfFile: configDir + "/.oauth_token", encoding: .utf8) else {
            return nil
        }
        let token = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return token.isEmpty ? nil : token
    }

    // MARK: - OAuth Live Quota

    private func fetchOAuthQuota(
        context: ClaudeAccountContext,
        token: String,
        allowKeychainPlanLookup: Bool
    ) async throws -> QuotaSnapshot {
        guard let url = URL(string: "https://api.anthropic.com/api/oauth/usage") else {
            throw ProviderFetchError.networkError(underlying: URLError(.badURL))
        }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")

        let (data, response): (Data, URLResponse)
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw ProviderFetchError.networkError(underlying: error)
        }

        if let http = response as? HTTPURLResponse {
            switch http.statusCode {
            case 200: break
            case 401, 403: throw ProviderFetchError.invalidCredential
            case 429:
                context.cache.deferRequests(retryAfter: http.value(forHTTPHeaderField: "Retry-After"))
                throw ProviderFetchError.rateLimited
            default: throw ProviderFetchError.parsingError("HTTP \(http.statusCode)")
            }
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .custom { decoder in
            let container = try decoder.singleValueContainer()
            let string = try container.decode(String.self)
            let withFractional = ISO8601DateFormatter()
            withFractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
            if let date = withFractional.date(from: string) { return date }
            let plain = ISO8601DateFormatter()
            plain.formatOptions = [.withInternetDateTime]
            if let date = plain.date(from: string) { return date }
            throw DecodingError.dataCorruptedError(in: container, debugDescription: "Unparseable date: \(string)")
        }

        let usage: ClaudeOAuthUsageResponse
        do {
            usage = try decoder.decode(ClaudeOAuthUsageResponse.self, from: data)
        } catch {
            throw ProviderFetchError.parsingError("OAuth decode failed: \(error.localizedDescription)")
        }

        // The profile endpoint shares Anthropic's tight OAuth request budget.
        // Credential metadata is normally sufficient for the plan, so the
        // second authenticated request is only made when the plan is unknown
        // or this token has not been profiled yet — once per token, and a
        // token from a `/login` to another account is a new token.
        var plan = resolveClaudePlanInfo(
            allowKeychainLookup: allowKeychainPlanLookup,
            store: context.keychainStore
        )
        var accountFingerprint = context.cache.cachedFingerprint(forToken: token)
        var organizationID = context.cache.cachedOrganizationID(forToken: token)
        if plan == nil || accountFingerprint == nil || organizationID == nil,
           let profile = await fetchOAuthProfile(token: token) {
            if plan == nil { plan = profile.plan }
            if let fingerprint = profile.accountFingerprint {
                accountFingerprint = fingerprint
                context.cache.storeFingerprint(fingerprint, forToken: token)
            }
            if let id = profile.organizationID, UUID(uuidString: id) != nil {
                organizationID = id
                context.cache.storeOrganizationID(id, forToken: token)
            }
        }
        let creditOrganizationID = organizationID
        async let prepaidBalance = ClaudePrepaidCreditsClient().fetchBalance(token: token, organizationID: creditOrganizationID)

        let fableWeeklyWindow = usage.fableWeeklyWindow

        // Targeted diagnostic: one-shot dump of plan + per-model field state
        // so we can tell, on any build, exactly why the Fable/Opus meters
        // do or don't render. Prints once per process launch.
        ClaudeModelLimitDiagnostics.shared.logOnce(
            plan: plan,
            fable: fableWeeklyWindow,
            sonnet: usage.sevenDaySonnet,
            opus: usage.sevenDayOpus
        )

        var windows: [QuotaWindow] = []
        if let w = usage.fiveHour, let utilization = w.utilization {
            windows.append(QuotaWindow(
                label: "Session",
                windowKind: .session,
                used: utilization,
                total: 100,
                resetDate: w.resetAt,
                unit: "%",
                subtitle: "5-hour rolling window"
            ))
        }
        if let w = usage.sevenDay, let utilization = w.utilization {
            windows.append(QuotaWindow(
                label: "Weekly",
                windowKind: .weekly,
                used: utilization,
                total: 100,
                resetDate: w.resetAt,
                unit: "%",
                subtitle: "7-day rolling window"
            ))
        }
        // Max-plan tokens get additional weekly caps for specific models.
        // The live response shape is the source of truth: if Anthropic sends
        // utilization, show the meter even when `resets_at` is absent.
        if let fableWindow = ClaudeOAuthModelWindowMapper.fableQuotaWindow(
            from: fableWeeklyWindow
        ) {
            windows.append(fableWindow)
        }
        if let opusWindow = ClaudeOAuthModelWindowMapper.quotaWindow(
            label: "Opus",
            subtitle: "Opus 7-day rolling window",
            from: usage.sevenDayOpus
        ) {
            windows.append(opusWindow)
        }

        var stats: [QuotaStat] = []
        let modelWindows: [(String, ClaudeOAuthWindow?)] = [
            ("Opus 7d", usage.sevenDayOpus),
            ("Fable 7d", fableWeeklyWindow),
            ("OAuth Apps 7d", usage.sevenDayOAuthApps)
        ]
        for (label, window) in modelWindows {
            if let w = window, let utilization = w.utilization {
                stats.append(QuotaStat(
                    label: label,
                    value: utilization,
                    unit: "%",
                    subtitle: "Model-specific weekly utilization"
                ))
            }
        }

        var balances = ClaudeUsageCreditMapper.extraUsageBalances(from: usage.extraUsage)
        if let prepaid = await prepaidBalance {
            balances.insert(prepaid, at: 0)
        }

        return QuotaSnapshot(
            providerID: .claude,
            displayName: "Claude Code",
            planName: plan?.displayName ?? "Claude Code",
            windows: windows,
            stats: stats,
            balances: balances,
            fetchState: .success,
            fetchedAt: Date(),
            accountSlot: context.account.slot,
            accountFingerprint: accountFingerprint
        )
    }

    private func fetchOAuthProfile(token: String) async -> ClaudeOAuthProfileInfo? {
        guard let url = URL(string: "https://api.anthropic.com/api/oauth/profile") else {
            return nil
        }

        var request = URLRequest(url: url, timeoutInterval: 3)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                print("[ClaudeProvider] OAuth profile unavailable; retaining credential plan metadata")
                return nil
            }

            let profile = try JSONDecoder().decode(ClaudeOAuthProfileResponse.self, from: data)
            return ClaudeOAuthProfileInfo(plan: profile.planInfo, accountFingerprint: profile.accountFingerprint,
                                          organizationID: profile.organization?.uuid)
        } catch {
            print("[ClaudeProvider] OAuth profile lookup failed; retaining credential plan metadata")
            return nil
        }
    }
}

struct ClaudeHeatmapEventBucketer {
    static let defaultRetentionDays = 35

    static func events(
        from records: [ClaudeUsageRecord],
        now: Date = Date(),
        calendar: Calendar = .current,
        retentionDays: Int = defaultRetentionDays
    ) -> [UsageEvent] {
        bucketing(
            records.map {
                UsageEvent(timestamp: $0.timestamp, tokens: $0.tokens, model: "Claude", type: .bucket)
            },
            now: now,
            calendar: calendar,
            retentionDays: retentionDays
        )
    }

    /// Folds arbitrary usage events onto the same 2-hour grid the transcript
    /// scan produces, so a second source of Claude usage can be merged against
    /// that scan *by key* rather than concatenated onto it.
    static func bucketing(
        _ events: [UsageEvent],
        now: Date = Date(),
        calendar: Calendar = .current,
        retentionDays: Int = defaultRetentionDays
    ) -> [UsageEvent] {
        let horizon = now.addingTimeInterval(-Double(retentionDays) * 24 * 60 * 60)
        var tokenTotals: [ClaudeHeatmapBucketKey: Double] = [:]
        var bucketStarts: [ClaudeHeatmapBucketKey: Date] = [:]

        for event in events where event.timestamp >= horizon {
            let key = ClaudeHeatmapBucketKey(date: event.timestamp, calendar: calendar)
            tokenTotals[key, default: 0] += event.tokens ?? 0
            bucketStarts[key] = key.bucketStart(calendar: calendar)
        }

        return tokenTotals.compactMap { key, tokens in
            guard let bucketStart = bucketStarts[key], tokens > 0 else { return nil }
            return UsageEvent(
                timestamp: bucketStart,
                tokens: tokens,
                model: "Claude",
                type: .bucket
            )
        }
        .sorted { $0.timestamp > $1.timestamp }
    }
}
