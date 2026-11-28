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
    let supplementalEvents: @Sendable () -> [UsageEvent]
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


}
