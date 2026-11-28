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
// MARK: - GeminiLocalStateReader

struct GeminiLocalStateReader {
    let fileManager: FileManager
    let decoder: JSONDecoder
    let cliQuota: GeminiCLIQuota?

    static let cacheKey = "gemini_snapshot_cache"
    static let cacheDateKey = "gemini_snapshot_cache_date"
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

}
