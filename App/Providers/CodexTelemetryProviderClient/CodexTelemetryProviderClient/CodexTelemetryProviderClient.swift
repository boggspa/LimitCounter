import Foundation
import CryptoKit
import SQLite3

/// Reads local Codex telemetry and metadata.
/// This is a no-API, user-controlled source.
// MARK: - CodexTelemetryProviderClient
// MARK: - CodexTelemetryProviderClient
public struct CodexTelemetryProviderClient: ProviderClient {
    public let providerID: ProviderID = .codexTelemetry

    let fileManager: FileManager
    let previousEvents: @Sendable () -> [UsageEvent]
    let parseCache: TelemetryParseCache
    private let supplementalEvents: @Sendable () -> [UsageEvent]
    // 30 days: matches the heatmap window so historical activity remains
    // visible even after a multi-day quiet period on Codex CLI.
    let sessionScanLookback: TimeInterval = 30 * 24 * 60 * 60
    // A heavy day spans ~200 session files, so the previous cap of 4 could not
    // see a day's usage at all. Matches the file budget the backfill path
    // already declares acceptable below; the cost of raising both this and
    // `maxSessionTelemetryBytes` is carried by TelemetryParseCache, which makes
    // re-scanning an unchanged session free.
    let maxSessionTelemetryFiles = 80
    // Sessions are tail-read. At 1 MB a busy day's rollouts surrendered only
    // their last few turns — measured against this machine's logs, 1 MB
    // recovered 12% of a day's tokens where 8 MB recovers 93%, because the
    // per-turn deltas that make up the bulk of a session sit further back in
    // the file. Matches `maxTextTelemetryBytes`.
    let maxSessionTelemetryBytes = 8 * 1024 * 1024
    let maxTextTelemetryBytes = 8 * 1024 * 1024
    let maxEventsPerHeatmapBucket = 8
    static let parseCacheProvider = "codexTelemetry"

    public init(fileManager: FileManager = .default) {
        self.init(
            fileManager: fileManager,
            previousEvents: {
                QuotaSnapshotStore.shared.loadSnapshots()
                    .first { $0.providerID == .codexTelemetry }?.events ?? []
            },
            parseCache: .shared,
            supplementalEvents: { AGBenchUsageReader.loadEvents(forProviderKey: "codex") }
        )
    }

    init(
        fileManager: FileManager,
        previousEvents: @escaping @Sendable () -> [UsageEvent],
        parseCache: TelemetryParseCache,
        supplementalEvents: @escaping @Sendable () -> [UsageEvent]
    ) {
        self.fileManager = fileManager
        self.previousEvents = previousEvents
        self.parseCache = parseCache
        self.supplementalEvents = supplementalEvents
    }

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        let rootURL = resolvedTelemetryRootURL(credentials: credentials)
        let bookmarkData = telemetryBookmarkData(from: credentials)

        print("[CodexTelemetry] Reading local Codex logs from: \(rootURL.path)")

        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                var accessURL = rootURL
                var didStartAccessing = false

                if let bookmarkData,
                   let bookmarkedURL = SecurityScopedBookmarkResolver.resolvedSecurityScopedURL(from: bookmarkData) {
                    accessURL = bookmarkedURL
                    didStartAccessing = accessURL.startAccessingSecurityScopedResource()
                }

                defer {
                    if didStartAccessing {
                        accessURL.stopAccessingSecurityScopedResource()
                    }
                }

                do {
                    let snapshot = try self.loadSnapshot(rootURL: accessURL)
                    continuation.resume(returning: snapshot)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func loadSnapshot(rootURL: URL) throws -> QuotaSnapshot {
        let now = Date()
        let dayStart = now.addingTimeInterval(-24 * 60 * 60)
        let weekStart = now.addingTimeInterval(-7 * 24 * 60 * 60)
        let monthStart = now.addingTimeInterval(-30 * 24 * 60 * 60)

        let primaryScanFiles = discoverTelemetryURLs(in: rootURL)
        // Codex CLI's `logs_2.sqlite` keeps only a short telemetry tail
        // (we've observed ~10 days), but session JSONL files at
        // `sessions/YYYY/MM/DD/rollout-*.jsonl` extend much further
        // back, and the primary scan is bounded by
        // `maxSessionTelemetryFiles`. This targeted backfill picks up
        // session files only for dates that are *missing* from the
        // persisted snapshot — typically a one-shot expense on first
        // launch, then quiet forever because the persisted snapshot
        // retains the buckets.
        let backfillFiles = backfillSessionTelemetryURLs(in: rootURL, now: now)
        // The two lists overlap whenever a recent day is also a missing
        // day, and parsing one file twice counts its tokens twice.
        var seenScanPaths = Set<String>()
        let scanFiles = (primaryScanFiles + backfillFiles).filter {
            seenScanPaths.insert($0.url.path).inserted
        }
        if backfillFiles.isEmpty {
            print("[CodexTelemetry] Scanning \(scanFiles.count) telemetry sources")
        } else {
            print("[CodexTelemetry] Scanning \(scanFiles.count) telemetry sources (\(backfillFiles.count) historical backfill)")
        }

        var sessionEvents = 0.0
        var weekEvents = 0.0
        var monthEvents = 0.0
        var promptEvents24h = 0.0
        var responseEvents24h = 0.0
        var toolEvents24h = 0.0
        var approvalEvents24h = 0.0
        var tokenCount24h = 0.0
        var tokenCount7d = 0.0
        var conversationIDs = Set<String>()
        var lastActivity = Date.distantPast
        var events: [UsageEvent] = []

        // Session rollouts are append-only and mostly cold, so parsing them on
        // every refresh was the dominant cost of a scan. Cache per file and
        // only pay for the ones that changed. Bounded to a few multiples of the
        // primary scan so the store stays small; backfill's historical files
        // are read once and would never be looked up again.
        parseCache.prune(
            provider: Self.parseCacheProvider,
            keepingNewest: maxSessionTelemetryFiles * 3
        )

        for telemetryInfo in scanFiles {
            let parsed = cachedTelemetryRecords(for: telemetryInfo)
            guard !parsed.records.isEmpty else { continue }

            for (record, eventID) in zip(parsed.records, parsed.eventIDs) {
                guard record.timestamp <= now else { continue }
                events.append(UsageEvent(
                    id: eventID,
                    timestamp: record.timestamp,
                    tokens: record.tokenCount,
                    model: "Codex",
                    type: record.tokenCount > 0 ? .telemetry : .activity
                ))

                if record.timestamp >= now.addingTimeInterval(-5 * 60 * 60) {
                    sessionEvents += record.eventCount
                }
                if record.timestamp >= weekStart {
                    weekEvents += record.eventCount
                }
                if record.timestamp >= monthStart {
                    monthEvents += record.eventCount
                }

                if record.timestamp >= dayStart {
                    tokenCount24h += record.tokenCount
                    if record.isPrompt { promptEvents24h += record.eventCount }
                    if record.isResponse { responseEvents24h += record.eventCount }
                    if record.isToolEvent { toolEvents24h += record.eventCount }
                    if record.isApprovalEvent { approvalEvents24h += record.eventCount }
                }

                if record.timestamp >= weekStart {
                    tokenCount7d += record.tokenCount
                }

                if let cid = record.conversationID {
                    conversationIDs.insert(cid)
                }

                if record.timestamp > lastActivity {
                    lastActivity = record.timestamp
                }
            }
        }

        // No-op unless this scan actually parsed something new.
        parseCache.persist()

        // Previous behavior threw `notConfigured` whenever the lookback window
        // contained no recent activity, which made Codex flicker off the
        // dashboard and heatmap during quiet periods. We now return a valid
        // (possibly empty-events) snapshot so the provider stays configured,
        // and the heatmap retains any older cached events.

        let windows = [
            QuotaWindow(
                label: "Session Events",
                windowKind: .session,
                used: sessionEvents,
                total: nil,
                unit: "evt",
                subtitle: "Events in the last 5 hours"
            ),
            QuotaWindow(
                label: "Weekly Usage",
                windowKind: .weekly,
                used: weekEvents,
                total: nil,
                unit: "evt",
                subtitle: "Events in the last 7 days"
            )
        ]

        let stats = [
            QuotaStat(label: "24H Tokens", value: tokenCount24h, unit: "tok"),
            QuotaStat(label: "7D Tokens", value: tokenCount7d, unit: "tok"),
            QuotaStat(label: "24H Prompts", value: promptEvents24h, unit: "evt"),
            QuotaStat(label: "24H Responses", value: responseEvents24h, unit: "evt"),
            QuotaStat(label: "24H Tools", value: toolEvents24h, unit: "evt"),
            QuotaStat(label: "Active Threads", value: Double(conversationIDs.count), unit: "threads")
        ]

        let signals: [QuotaSignal] = []

        // AGBench's unified `usage.json` records every run including
        // Codex CLI invocations. Adding those events here means a user
        // who drives Codex through TaskWraith sees the corresponding
        // squares on the heatmap even if the underlying telemetry files
        // have rotated out of Codex's own SQLite/session retention.
        // No-op when the user hasn't granted the AGBench bookmark.
        let agbenchEvents = supplementalEvents()
        let mergedEvents = events + agbenchEvents

        let cappedEvents = cappedHeatmapEvents(from: mergedEvents, now: now)
        print("[CodexTelemetry] Loaded \(events.count) telemetry events + \(agbenchEvents.count) AGBench events, retaining \(cappedEvents.count) heatmap events")

        return QuotaSnapshot(
            providerID: .codexTelemetry,
            displayName: "Codex Telemetry",
            planName: "Local Logs",
            windows: windows,
            stats: stats,
            balances: [],
            signals: signals,
            events: cappedEvents,
            fetchState: .success,
            fetchedAt: lastActivity > .distantPast ? lastActivity : now
        )
    }

}
