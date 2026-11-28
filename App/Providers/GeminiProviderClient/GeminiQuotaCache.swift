import Foundation

/// Reads local Gemini CLI history and metadata from the user's machine.
/// This is a no-API, user-controlled source that turns session files into
/// normalized usage snapshots.
///
/// Request Quotas (based on Gemini CLI documentation):
/// - OAuth Personal (Google account): 1,000 requests/day
/// - API Key (free tier): 250 requests/day (Flash model only)
/// - Vertex AI Express: varies by account

// MARK: - GeminiQuotaCache

/// Per-cycle cache for the live quota response so we don't hammer Google's
/// endpoint at the dashboard's refresh interval. 90s fresh, 30 min stale fallback.
final class GeminiQuotaCache: @unchecked Sendable {
    static let shared = GeminiQuotaCache()
    private let freshTTL: TimeInterval = 90
    private let staleTTL: TimeInterval = 30 * 60
    private let lock = NSLock()
    private var stored: (windows: [QuotaWindow], fetchedAt: Date)?

    func fresh() -> [QuotaWindow]? {
        lock.lock(); defer { lock.unlock() }
        guard let stored, Date().timeIntervalSince(stored.fetchedAt) < freshTTL else { return nil }
        return stored.windows
    }
    func staleFallback() -> [QuotaWindow]? {
        lock.lock(); defer { lock.unlock() }
        guard let stored, Date().timeIntervalSince(stored.fetchedAt) < staleTTL else { return nil }
        return stored.windows
    }
    func store(_ windows: [QuotaWindow]) {
        lock.lock(); defer { lock.unlock() }
        stored = (windows, Date())
    }
}

