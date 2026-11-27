import Foundation

/// Reads local Gemini CLI history and metadata from the user's machine.
/// This is a no-API, user-controlled source that turns session files into
/// normalized usage snapshots.
///
/// Request Quotas (based on Gemini CLI documentation):
/// - OAuth Personal (Google account): 1,000 requests/day
/// - API Key (free tier): 250 requests/day (Flash model only)
/// - Vertex AI Express: varies by account
// MARK: - Support
public struct GeminiProviderClient: ProviderClient {
    public let providerID: ProviderID = .gemini

    private let fileManager: FileManager

    // Throttling for CLI-based quota fetch (e.g. 1 minute)
    private static var lastCLIFetch: Date?
    private static var cachedCLIQuota: GeminiCLIQuota?
    private static let cliFetchInterval: TimeInterval = 60

    public init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        let rootURL = resolvedGeminiRootURL(credentials: credentials)
        let bookmarkData = geminiBookmarkData(from: credentials)

        // Resolve security-scoped bookmark up front; both the live OAuth read
        // (oauth_creds.json) and the local history scan share it.
        var accessURL = rootURL
        var didStartAccessing = false
        if let bookmarkData,
           let bookmarkedURL = Self.resolvedSecurityScopedURL(from: bookmarkData) {
            accessURL = bookmarkedURL
            didStartAccessing = accessURL.startAccessingSecurityScopedResource()
            print("[GeminiProvider] Using security-scoped bookmark: \(accessURL.path)")
        }
        defer {
            if didStartAccessing {
                accessURL.stopAccessingSecurityScopedResource()
            }
        }

        // Try the live Code Assist quota endpoint first — same source the CLI
        // uses for its `/model` view, so what we render matches `gemini` exactly.
        var liveWindows: [QuotaWindow]? = nil
        if let token = await GeminiOAuthTokenManager.shared.currentAccessToken(geminiRootURL: accessURL) {
            liveWindows = await GeminiLiveQuotaFetcher.fetchWindows(accessToken: token)
        }

        // Always run the local reader so we still surface events, stats,
        // signals, and balances even when the live API is reachable. The local
        // reader's CLI-spawn path is no-op'd in sandbox; we keep its other work.
        let reader = GeminiLocalStateReader(fileManager: fileManager, cliQuota: nil)
        print("[GeminiProvider] Reading local Gemini CLI data from: \(accessURL.path)")

        let local: QuotaSnapshot
        do {
            local = try await runOffMain {
                try reader.loadSnapshot(rootURL: accessURL, credentials: credentials)
            }
        } catch {
            // If the local read fails AND we have live windows, return a
            // synthetic snapshot using only the live data. Otherwise rethrow.
            if let liveWindows, !liveWindows.isEmpty {
                return QuotaSnapshot(
                    providerID: .gemini,
                    displayName: "Gemini CLI",
                    planName: "Google Account",
                    windows: liveWindows,
                    fetchState: .success,
                    fetchedAt: Date()
                )
            }
            throw error
        }

        // Merge: live windows replace the heuristic ones when available;
        // everything else (events, stats, balances, signals) comes from local.
        if let liveWindows, !liveWindows.isEmpty {
            return QuotaSnapshot(
                id: local.id,
                providerID: local.providerID,
                displayName: local.displayName,
                planName: local.planName,
                windows: liveWindows,
                stats: local.stats,
                balances: local.balances,
                signals: local.signals,
                events: local.events,
                fetchState: .success,
                fetchedAt: Date()
            )
        }

        // No live data → fall back to the existing local-only snapshot.
        return local
    }

    /// Hops to a background queue without using `withCheckedThrowingContinuation`
    /// at the call site, so the security-scoped access bracketing stays clean.
    private func runOffMain<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func fetchCLIQuotaIfNecessary() async -> GeminiCLIQuota? {
        let now = Date()

        var shouldFetch = true
        if let last = Self.lastCLIFetch, now.timeIntervalSince(last) < Self.cliFetchInterval {
            shouldFetch = false
        }

        // Even if within interval, if we have a resetDate that has passed, we should re-fetch
        if let cached = Self.cachedCLIQuota, let resetDate = cached.resetDate, resetDate < now {
            print("[GeminiProvider] Cached resetDate \(resetDate) has passed, forcing re-fetch.")
            shouldFetch = true
        }

        if !shouldFetch, let last = Self.lastCLIFetch {
            print("[GeminiProvider] Using cached CLI quota from \(last)")
            return Self.cachedCLIQuota
        }

        print("[GeminiProvider] Invoking Gemini CLI for real-time quota...")
        let quota = await GeminiCLIExecutor.fetchRealTimeQuota()

        if quota != nil {
            Self.lastCLIFetch = now
            Self.cachedCLIQuota = quota
        }

        return quota
    }

    private func resolvedGeminiRootURL(credentials: ProviderCredential?) -> URL {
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
        return URL(fileURLWithPath: realHomePath).appendingPathComponent(".gemini")
    }

    private func geminiBookmarkData(from credentials: ProviderCredential?) -> Data? {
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
}

struct GeminiLocalStateReader {
    private let fileManager: FileManager
    private let decoder: JSONDecoder
    private let cliQuota: GeminiCLIQuota?

    private static let cacheKey = "gemini_snapshot_cache"
    private static let cacheDateKey = "gemini_snapshot_cache_date"
    private let cacheValidityInterval: TimeInterval = 5 * 60 // 5 minutes

    init(fileManager: FileManager, cliQuota: GeminiCLIQuota? = nil) {
        self.fileManager = fileManager
        self.decoder = JSONDecoder()
        // Gemini CLI stamps every session line with JavaScript's
        // `toISOString()`, which always carries milliseconds. `.iso8601`
        // rejected those before Foundation's ISO 8601 parsing became lenient
        // in Swift 6.2, skipping every message line; parse them explicitly
        // so the reader never depends on that behaviour.
        self.decoder.dateDecodingStrategy = ISO8601Timestamp.decodingStrategy
        self.cliQuota = cliQuota
    }

    func loadSnapshot(rootURL: URL, credentials: ProviderCredential?) throws -> QuotaSnapshot {
        let latestFileDate = getLatestFileModificationDate(rootURL: rootURL)

        if let cached = loadCachedSnapshot(latestFileDate: latestFileDate) {
            print("[GeminiProvider] Using cached snapshot (latest file: \(latestFileDate))")
            return cached
        }

        let snapshot = try loadSnapshotUncached(rootURL: rootURL, credentials: credentials, latestFileDate: latestFileDate)
        cacheSnapshot(snapshot, latestFileDate: latestFileDate)
        return snapshot
    }

    /// Modern Gemini CLI writes session files as `.jsonl` (line-delimited
    /// JSON: one session-metadata line followed by per-message lines).
    /// Older versions wrote a single `.json` object. We accept both so
    /// the cache invalidates correctly when new sessions land — without
    /// this, only `.json` mtimes were tracked and the cache stuck on the
    /// last `.json` file's date indefinitely once the CLI switched
    /// formats.
    private static func isGeminiSessionFile(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ext == "json" || ext == "jsonl"
    }

    private func getLatestFileModificationDate(rootURL: URL) -> Date {
        let tmpRoot = rootURL.appendingPathComponent("tmp")
        guard fileManager.fileExists(atPath: tmpRoot.path) else {
            return .distantPast
        }

        var latestDate = Date.distantPast
        let projectDirs = (try? fileManager.contentsOfDirectory(at: tmpRoot, includingPropertiesForKeys: nil)) ?? []

        for projectDir in projectDirs {
            let chatsDir = projectDir.appendingPathComponent("chats")
            guard fileManager.fileExists(atPath: chatsDir.path) else { continue }

            let sessionFiles = (try? fileManager.contentsOfDirectory(at: chatsDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []
            for fileURL in sessionFiles where Self.isGeminiSessionFile(fileURL) {
                if let fileDate = try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate {
                    latestDate = max(latestDate, fileDate)
                }
            }
        }

        return latestDate
    }

    /// Parses a single Gemini session file, transparently handling both
    /// the legacy `.json` (one-object-per-file) and modern `.jsonl`
    /// (one-line-per-record) formats. Returns nil if the file is neither
    /// parseable nor recoverable.
    func parseGeminiSessionFile(at fileURL: URL) -> GeminiSessionFile? {
        guard let data = try? Data(contentsOf: fileURL) else {
            return nil
        }

        // Try the legacy single-object format first; cheapest case.
        if let session = try? decoder.decode(GeminiSessionFile.self, from: data) {
            return session
        }

        // Fall back to line-delimited JSONL. First line is session
        // metadata `{sessionId, projectHash, startTime, lastUpdated,
        // kind}`; subsequent lines are individual messages whose schema
        // matches `GeminiMessage`. Lines that fail to decode as either
        // are skipped — the format includes occasional non-message
        // records (tool calls, etc.) that we don't need to count.
        guard let text = String(data: data, encoding: .utf8) else {
            return nil
        }

        var sessionId: String?
        var messages: [GeminiMessage] = []

        for line in text.split(whereSeparator: \.isNewline) {
            guard let lineData = line.data(using: .utf8) else { continue }

            if let message = try? decoder.decode(GeminiMessage.self, from: lineData) {
                messages.append(message)
                continue
            }

            if sessionId == nil,
               let metadata = try? decoder.decode(GeminiSessionMetadata.self, from: lineData) {
                sessionId = metadata.sessionId
            }
        }

        // Treat the file as a session only if we got at least one
        // message — otherwise downstream counters would be misled by a
        // "session with zero messages" that we couldn't actually parse.
        guard !messages.isEmpty else { return nil }
        return GeminiSessionFile(sessionId: sessionId ?? fileURL.lastPathComponent, messages: messages)
    }

    private func loadCachedSnapshot(latestFileDate: Date) -> QuotaSnapshot? {
        let defaults = UserDefaults.standard

        guard let cachedDate = defaults.object(forKey: Self.cacheDateKey) as? Date else {
            return nil
        }

        guard cachedDate == latestFileDate else {
            return nil
        }

        guard let data = defaults.data(forKey: Self.cacheKey) else {
            return nil
        }

        guard let cached = try? decoder.decode(QuotaSnapshot.self, from: data) else {
            return nil
        }

        return cached
    }

    private func cacheSnapshot(_ snapshot: QuotaSnapshot, latestFileDate: Date) {
        let defaults = UserDefaults.standard
        guard let data = try? encoder().encode(snapshot) else {
            return
        }

        defaults.set(data, forKey: Self.cacheKey)
        defaults.set(latestFileDate, forKey: Self.cacheDateKey)
    }

    private func encoder() -> JSONEncoder {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }

    func loadSnapshotUncached(rootURL: URL, credentials: ProviderCredential?, latestFileDate: Date) throws -> QuotaSnapshot {
        guard fileManager.fileExists(atPath: rootURL.path) else {
            throw ProviderFetchError.notConfigured
        }

        let metadata = loadMetadata(rootURL: rootURL)
        let limitPreset = resolvedGeminiLimitPreset(from: credentials)
        let limitProfile = resolvedGeminiLimitProfile(
            for: limitPreset,
            authType: metadata.authType,
            activeEmail: metadata.activeEmail
        )

        let now = Date()
        let dayStart = now.addingTimeInterval(-24 * 60 * 60)
        let weekStart = now.addingTimeInterval(-7 * 24 * 60 * 60)
        let monthStart = now.addingTimeInterval(-30 * 24 * 60 * 60)

        var totalInput: Double = 0
        var totalOutput: Double = 0
        var totalThoughts: Double = 0
        var totalCached: Double = 0

        var dayInput: Double = 0
        var dayOutput: Double = 0
        var weekInput: Double = 0
        var weekOutput: Double = 0
        var monthInput: Double = 0
        var monthOutput: Double = 0

        var latestSessionDate = Date.distantPast

        var conversationCount = 0
        var latestActivity = Date.distantPast

        // Request counting for quota meters
        var dailyRequests: Double = 0
        var weeklyRequests: Double = 0
        var totalRequests: Double = 0
        var oldestDailyRequestAt: Date?
        var oldestWeeklyRequestAt: Date?

        // Per-model quota tracking from error messages
        var modelQuotas: [String: ModelQuotaInfo] = [:]
        var events: [UsageEvent] = []

        // Gemini CLI stores active session history in tmp/<project>/chats/
        let tmpRoot = rootURL.appendingPathComponent("tmp")

        if fileManager.fileExists(atPath: tmpRoot.path) {
            let projectDirs = (try? fileManager.contentsOfDirectory(at: tmpRoot, includingPropertiesForKeys: nil)) ?? []

            for projectDir in projectDirs {
                let chatsDir = projectDir.appendingPathComponent("chats")
                guard fileManager.fileExists(atPath: chatsDir.path) else { continue }

                let sessionFiles = (try? fileManager.contentsOfDirectory(at: chatsDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []

                for fileURL in sessionFiles where Self.isGeminiSessionFile(fileURL) {
                    guard let session = parseGeminiSessionFile(at: fileURL) else {
                        continue
                    }

                    conversationCount += 1
                    let fileDate = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast

                    if fileDate > latestSessionDate {
                        latestSessionDate = fileDate
                    }

                    // Parse per-model quota errors from messages
                    // First, build a timeline of models used in this session
                    var modelTimeline: [(timestamp: Date, model: String)] = []
                    for message in session.messages {
                        if let modelName = message.model, let timestamp = message.timestamp {
                            modelTimeline.append((timestamp: timestamp, model: modelName))
                        }
                    }

                    for message in session.messages {
                        guard let timestamp = message.timestamp else {
                            continue
                        }

                        if timestamp > latestActivity {
                            latestActivity = timestamp
                        }

                        // Each message in a Gemini session file includes tokens for that specific turn.
                        // We must accumulate tokens from all turns to get the total API usage.
                        if let tokens = message.tokens {
                            totalInput += tokens.input
                            totalOutput += tokens.output
                            totalThoughts += tokens.thoughts ?? 0
                            totalCached += tokens.cached ?? 0

                            events.append(UsageEvent(
                                timestamp: timestamp,
                                tokens: tokens.input + tokens.output,
                                model: message.model,
                                type: .message
                            ))

                            if timestamp >= dayStart {
                                dayInput += tokens.input
                                dayOutput += tokens.output
                            }
                            if timestamp >= weekStart {
                                weekInput += tokens.input
                                weekOutput += tokens.output
                            }
                            if timestamp >= monthStart {
                                monthInput += tokens.input
                                monthOutput += tokens.output
                            }
                        }

                        if message.type == "gemini", let modelName = message.model {
                            let displayModel = formatModelName(modelName)
                            recordRequest(
                                at: timestamp,
                                modelName: displayModel,
                                dayStart: dayStart,
                                weekStart: weekStart,
                                modelQuotas: &modelQuotas,
                                totalRequests: &totalRequests,
                                dailyRequests: &dailyRequests,
                                weeklyRequests: &weeklyRequests,
                                oldestDailyRequestAt: &oldestDailyRequestAt,
                                oldestWeeklyRequestAt: &oldestWeeklyRequestAt
                            )
                        }

                        // Check for quota errors
                        guard let content = message.content else { continue }
                        if message.type == "error", let resetInfo = parseQuotaReset(from: content, referenceDate: timestamp) {
                                let resolvedModel = message.model
                                    ?? findMostRecentModel(before: timestamp, in: modelTimeline)
                                    ?? metadata.defaultModel
                                    ?? "unknown"
                                let displayModel = formatModelName(resolvedModel)
                                recordRequest(
                                    at: timestamp,
                                    modelName: displayModel,
                                    dayStart: dayStart,
                                    weekStart: weekStart,
                                    modelQuotas: &modelQuotas,
                                    totalRequests: &totalRequests,
                                    dailyRequests: &dailyRequests,
                                    weeklyRequests: &weeklyRequests,
                                    oldestDailyRequestAt: &oldestDailyRequestAt,
                                    oldestWeeklyRequestAt: &oldestWeeklyRequestAt
                                )
                                let existingInfo = modelQuotas[displayModel] ?? ModelQuotaInfo(modelName: displayModel)
                                var updatedInfo = existingInfo

                                if let existingReset = updatedInfo.resetDate {
                                    updatedInfo.resetDate = max(existingReset, resetInfo.resetDate)
                                } else {
                                    updatedInfo.resetDate = resetInfo.resetDate
                                }
                                updatedInfo.isExhausted = resetInfo.isExhausted
                                updatedInfo.errorCount += 1
                                if updatedInfo.firstErrorDate == nil {
                                    updatedInfo.firstErrorDate = timestamp
                                }
                                modelQuotas[displayModel] = updatedInfo
                        }
                    }
                }
            }
        }

        print("[GeminiProvider] Final counts: conversations=\(conversationCount), totalInput=\(totalInput), totalRequests=\(totalRequests), modelQuotas=\(modelQuotas.count)")

        guard conversationCount > 0 || totalInput > 0 || !modelQuotas.isEmpty else {
            throw ProviderFetchError.notConfigured
        }

        // Apply CLI-sourced authoritative quota data if available
        let dailyLimit = cliQuota?.dailyLimit ?? limitProfile.dailyRequestLimit
        let remainingRequests = cliQuota?.remainingRequests
        let authoritativeResetDate = cliQuota?.resetDate

        var windows: [QuotaWindow] = []

        let targetModels = ["Flash", "Flash Lite", "Pro"]
        var processedModels = Set<String>()

        for targetModel in targetModels {
            let info = modelQuotas[targetModel] ?? ModelQuotaInfo(modelName: targetModel)
            processedModels.insert(targetModel)

            let perModelLimit = limitProfile.modelRequestLimit(for: targetModel)
            let modelResetDate = info.isExhausted
                ? (info.resetDate ?? rollingResetDate(from: info.oldestDailyRequestAt ?? Date(), duration: 24 * 60 * 60))
                : rollingResetDate(from: info.oldestDailyRequestAt ?? Date(), duration: 24 * 60 * 60)

            windows.append(QuotaWindow(
                label: targetModel,
                windowKind: .custom,
                used: info.dailyRequests,
                total: perModelLimit,
                resetDate: modelResetDate,
                unit: "req",
                subtitle: nil
            ))
        }

        // Add any other models we saw
        let otherModels = modelQuotas.values.filter {
            !processedModels.contains($0.modelName)
            && ($0.dailyRequests > 0 || $0.weeklyRequests > 0 || $0.isExhausted)
        }.sorted {
            if $0.isExhausted != $1.isExhausted { return $0.isExhausted && !$1.isExhausted }
            return $0.modelName < $1.modelName
        }

        for info in otherModels {
            let perModelLimit = limitProfile.modelRequestLimit(for: info.modelName)
            let modelResetDate = info.isExhausted
                ? (info.resetDate ?? rollingResetDate(from: info.oldestDailyRequestAt ?? Date(), duration: 24 * 60 * 60))
                : rollingResetDate(from: info.oldestDailyRequestAt ?? Date(), duration: 24 * 60 * 60)

            windows.append(QuotaWindow(
                label: info.modelName,
                windowKind: .custom,
                used: info.dailyRequests,
                total: perModelLimit,
                resetDate: modelResetDate,
                unit: "req",
                subtitle: nil
            ))
        }

        // Used vs Remaining adjustment: If we have authoritative "remaining",
        // we can calculate a more accurate "used" if our local counting is behind.
        let correctedDailyUsed: Double
        if let remaining = remainingRequests, dailyLimit > 0 {
            correctedDailyUsed = max(dailyRequests, dailyLimit - remaining)
        } else {
            correctedDailyUsed = dailyRequests
        }

        // Always show generic daily/weekly request windows
        windows.append(contentsOf: [
            QuotaWindow(
                label: "Daily Requests",
                windowKind: .daily,
                used: correctedDailyUsed,
                total: dailyLimit,
                resetDate: authoritativeResetDate ?? rollingResetDate(from: oldestDailyRequestAt, duration: 24 * 60 * 60),
                unit: "req",
                subtitle: cliQuota != nil ? "Auth. CLI Data" : nil
            ),
            QuotaWindow(
                label: "Weekly Requests",
                windowKind: .weekly,
                used: weeklyRequests,
                total: limitProfile.weeklyRequestLimit,
                resetDate: rollingResetDate(from: oldestWeeklyRequestAt, duration: 7 * 24 * 60 * 60),
                unit: "req",
                subtitle: nil
            )
        ])

        var stats = [
            QuotaStat(label: "24H Tokens", value: dayInput + dayOutput, unit: "tok"),
            QuotaStat(label: "7D Tokens", value: weekInput + weekOutput, unit: "tok"),
            QuotaStat(label: "30D Tokens", value: monthInput + monthOutput, unit: "tok"),
            QuotaStat(label: "Total Input", value: totalInput, unit: "tok"),
            QuotaStat(label: "Total Output", value: totalOutput, unit: "tok")
        ]

        if totalThoughts > 0 {
            stats.append(QuotaStat(label: "Thinking Tokens", value: totalThoughts, unit: "tok"))
        }

        if totalCached > 0 {
            stats.append(QuotaStat(label: "Cached Tokens", value: totalCached, unit: "tok"))
        }

        stats.append(QuotaStat(label: "Sessions", value: Double(conversationCount), unit: "chats"))
        stats.append(QuotaStat(label: "24H Requests", value: correctedDailyUsed, unit: "req"))
        stats.append(QuotaStat(label: "Total Requests", value: totalRequests, unit: "req"))

        // Add per-model stats if available
        if !modelQuotas.isEmpty {
            for (modelName, quotaInfo) in modelQuotas {
                let displayName = formatModelName(modelName)
                stats.append(QuotaStat(
                    label: "\(displayName) Status",
                    value: Double(quotaInfo.errorCount),
                    unit: quotaInfo.isExhausted ? "errors" : "ok"
                ))
            }
        }

        var signals: [QuotaSignal] = []
        if let email = metadata.activeEmail {
            signals.append(
                QuotaSignal(
                    kind: .unexpectedRecovery,
                    title: "Active Google Account",
                    // Not the address. `QuotaSignal` is not a local-only type:
                    // it rides inside `QuotaSnapshot.signals` into the App Group
                    // cache the widget reads and into the CloudKit payload, so an
                    // email interpolated here left the machine. What actually
                    // changes the user's expectations is which ceiling set
                    // applies, and the workspace test already derives that from
                    // the address without repeating it.
                    message: isLikelyWorkspaceEmail(email)
                        ? "Using a Gemini CLI session signed in to a Google Workspace account, so Workspace ceilings apply."
                        : "Using a Gemini CLI session signed in to a personal Google account, so Google Account ceilings apply.",
                    severity: .info,
                    detectedAt: now
                )
            )
        }

        // Add signals for exhausted models
        for (modelName, quotaInfo) in modelQuotas where quotaInfo.isExhausted {
            let displayName = formatModelName(modelName)
            signals.append(
                QuotaSignal(
                    kind: .unexpectedRecovery,
                    title: "\(displayName) Quota Exhausted",
                    message: "\(displayName) model quota has been reached. Usage will be limited until reset.",
                    severity: .warning,
                    windowLabel: displayName,
                    detectedAt: quotaInfo.firstErrorDate ?? now
                )
            )
        }

        // Determine plan name based on auth type and email
        let planName: String
        switch metadata.authType {
        case "oauth-personal", "oauth":
            planName = isLikelyWorkspaceEmail(metadata.activeEmail) ? "Google Workspace" : "Google Account"
        case "api-key":
            planName = "API Key (Free)"
        case "vertex-express":
            planName = "Vertex Express"
        default:
            planName = metadata.authType != nil ? "Personal" : "Local"
        }

        // AGBench's unified `usage.json` records every run including
        // Gemini CLI invocations. Merging them in lets the heatmap
        // reflect TaskWraith-driven activity even where the local CLI
        // session file might be incomplete.
        let agbenchEvents = AGBenchUsageReader.loadEvents(forProviderKey: "gemini")
        let combinedEvents = events + agbenchEvents

        // Collapse per-message events to 2-hour heatmap buckets — same
        // shape Claude and Kimi use. The previous `prefix(1000)` cap let
        // dense recent days monopolize the quota and silently discarded
        // older April activity from the heatmap, even though those events
        // were parsed from disk. Bucketing caps at 12 buckets/day × 30 days
        // = 360 events max, comfortably representing the full window
        // without truncation.
        let bucketedEvents = bucketGeminiHeatmapEvents(from: combinedEvents, now: now)

        return QuotaSnapshot(
            providerID: .gemini,
            displayName: "Gemini CLI",
            planName: planName,
            windows: windows,
            stats: stats,
            balances: [],
            signals: signals,
            events: bucketedEvents,
            fetchState: .success,
            fetchedAt: latestActivity > .distantPast ? latestActivity : now
        )
    }

    /// Aggregates per-message events into 2-hour heatmap buckets. One
    /// `.bucket` event per (date, 2-hour) window where any activity was
    /// observed, with summed tokens. Bounded at 12 × 30 = 360 events for
    /// the heatmap window — naturally fits within downstream caps. The
    /// model field is set to the most-represented model in the bucket so
    /// `guessProviderFromModel` resolves correctly when the heatmap
    /// renders. Same pattern as `ClaudeHeatmapEventBucketer`.
    private func bucketGeminiHeatmapEvents(from events: [UsageEvent], now: Date) -> [UsageEvent] {
        let calendar = Calendar.current
        let horizon = now.addingTimeInterval(-30 * 24 * 60 * 60)

        struct BucketAcc {
            var tokens: Double = 0
            // Track per-model contributions so the dominant model wins
            // when the heatmap picks a representative event for the cell.
            var modelTokens: [String: Double] = [:]
        }

        var buckets: [Date: BucketAcc] = [:]

        for event in events where event.timestamp >= horizon {
            let bucketStart = geminiBucketStart(for: event.timestamp, calendar: calendar)
            var acc = buckets[bucketStart] ?? BucketAcc()
            let tokens = event.tokens ?? 0
            acc.tokens += tokens
            if let model = event.model, !model.isEmpty {
                acc.modelTokens[model, default: 0] += max(tokens, 1)
            }
            buckets[bucketStart] = acc
        }

        return buckets
            .map { bucketStart, acc -> UsageEvent in
                let dominantModel = acc.modelTokens.max(by: { $0.value < $1.value })?.key ?? "Gemini"
                return UsageEvent(
                    timestamp: bucketStart,
                    tokens: acc.tokens > 0 ? acc.tokens : nil,
                    model: dominantModel,
                    type: .bucket
                )
            }
            .sorted { $0.timestamp > $1.timestamp }
    }

    private func geminiBucketStart(for date: Date, calendar: Calendar) -> Date {
        let dayStart = calendar.startOfDay(for: date)
        let hour = calendar.component(.hour, from: date)
        let bucketIndex = max(0, min(11, hour / 2))
        return calendar.date(byAdding: .hour, value: bucketIndex * 2, to: dayStart)
            ?? dayStart.addingTimeInterval(Double(bucketIndex * 2 * 3600))
    }

    private func loadMetadata(rootURL: URL) -> GeminiMetadata {
        var metadata = GeminiMetadata()

        let accountsURL = rootURL.appendingPathComponent("google_accounts.json")
        if let data = try? Data(contentsOf: accountsURL),
           let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            metadata.activeEmail = json["active"] as? String
        }

        let settingsURL = rootURL.appendingPathComponent("settings.json")
        if let data = try? Data(contentsOf: settingsURL),
           let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            // Read auth type
            if let security = json["security"] as? [String: Any],
               let auth = security["auth"] as? [String: Any] {
                metadata.authType = auth["selectedType"] as? String
            }
            // Read default model
            if let model = json["model"] as? [String: Any],
               let modelName = model["name"] as? String {
                metadata.defaultModel = modelName
            }
        }

        return metadata
    }

    private func findMostRecentModel(before timestamp: Date, in timeline: [(timestamp: Date, model: String)]) -> String? {
        timeline
            .filter { $0.timestamp <= timestamp }
            .max { $0.timestamp < $1.timestamp }?
            .model
    }

    private func recordRequest(
        at timestamp: Date,
        modelName: String,
        dayStart: Date,
        weekStart: Date,
        modelQuotas: inout [String: ModelQuotaInfo],
        totalRequests: inout Double,
        dailyRequests: inout Double,
        weeklyRequests: inout Double,
        oldestDailyRequestAt: inout Date?,
        oldestWeeklyRequestAt: inout Date?
    ) {
        totalRequests += 1

        guard timestamp >= weekStart || modelQuotas[modelName] != nil else {
            return
        }

        var info = modelQuotas[modelName] ?? ModelQuotaInfo(modelName: modelName)
        if timestamp >= dayStart {
            dailyRequests += 1
            info.dailyRequests += 1
            if let existing = info.oldestDailyRequestAt {
                info.oldestDailyRequestAt = min(existing, timestamp)
            } else {
                info.oldestDailyRequestAt = timestamp
            }
            if let existing = oldestDailyRequestAt {
                oldestDailyRequestAt = min(existing, timestamp)
            } else {
                oldestDailyRequestAt = timestamp
            }
        }
        if timestamp >= weekStart {
            weeklyRequests += 1
            info.weeklyRequests += 1
            if let existing = info.oldestWeeklyRequestAt {
                info.oldestWeeklyRequestAt = min(existing, timestamp)
            } else {
                info.oldestWeeklyRequestAt = timestamp
            }
            if let existing = oldestWeeklyRequestAt {
                oldestWeeklyRequestAt = min(existing, timestamp)
            } else {
                oldestWeeklyRequestAt = timestamp
            }
        }
        modelQuotas[modelName] = info
    }

    private func rollingResetDate(from oldestRequestAt: Date?, duration: TimeInterval) -> Date? {
        guard let oldestRequestAt else { return nil }
        return oldestRequestAt.addingTimeInterval(duration)
    }

    private func resolvedGeminiLimitPreset(from credentials: ProviderCredential?) -> GeminiLimitPreset {
        guard let rawValue = credentials?.extraFields?[GeminiLimitPreset.storageKey],
              let preset = GeminiLimitPreset(rawValue: rawValue) else {
            return .automatic
        }
        return preset
    }

    private func resolvedGeminiLimitProfile(
        for preset: GeminiLimitPreset,
        authType: String?,
        activeEmail: String?
    ) -> GeminiLimitProfile {
        switch preset {
        case .automatic:
            switch authType {
            case "vertex-express":
                return .highThroughput
            case "api-key":
                return .conservative
            case "oauth-personal", "oauth":
                return isLikelyWorkspaceEmail(activeEmail) ? .highThroughput : .standard
            default:
                return .standard
            }
        case .conservative:
            return .conservative
        case .standard:
            return .standard
        case .highThroughput:
            return .highThroughput
        }
    }

    private func isLikelyWorkspaceEmail(_ email: String?) -> Bool {
        guard let email else { return false }
        let emailLower = email.lowercased()

        // Consumer email domains (definitely not workspace)
        let consumerDomains = [
            "gmail.com", "googlemail.com",
            "hotmail.com", "hotmail.co.uk", "live.com", "outlook.com", "msn.com",
            "yahoo.com", "yahoo.co.uk", "yahoo.co.in",
            "aol.com", "icloud.com", "me.com", "mac.com",
            "protonmail.com", "proton.me",
            "mail.com", "gmx.com", "gmx.net"
        ]

        // Check if it's a consumer domain
        for domain in consumerDomains {
            if emailLower.hasSuffix("@\(domain)") {
                return false
            }
        }

        // Positive detection for enterprise/education domains
        // .edu, .org, .gov, .mil are almost always institutional
        let institutionalTLDs = ["edu", "org", "gov", "mil"]
        for tld in institutionalTLDs {
            if emailLower.hasSuffix(".\(tld)") {
                return true
            }
        }

        // Company domains (non-consumer, non-institutional) are likely workspace
        // This is a reasonable default heuristic
        return true
    }
}

