import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - MistralVibeUsageReader

extension MistralVibeUsageReader {

    /// Nil when the file cannot be read, which is retried next scan rather
    /// than cached.
    static func sessionMeta(
        for candidate: (url: URL, modified: Date?, size: Int),
        parseCache: TelemetryParseCache
    ) -> CachedSessionMeta? {
        if let modified = candidate.modified,
           let cached = parseCache.value(
            CachedSessionMeta.self,
            provider: parseCacheProvider,
            path: candidate.url.path,
            modifiedAt: modified,
            size: candidate.size
           ) {
            return cached
        }
        guard let data = boundedFileData(at: candidate.url, maximumBytes: 1_048_576) else { return nil }
        let meta = CachedSessionMeta(data: data)
        if let modified = candidate.modified {
            parseCache.store(
                meta,
                provider: parseCacheProvider,
                path: candidate.url.path,
                modifiedAt: modified,
                size: candidate.size
            )
        }
        return meta
    }
    static func normalizedSessionsURL(_ selectedURL: URL) -> URL {
        if selectedURL.lastPathComponent == "meta.json" {
            return selectedURL.deletingLastPathComponent().deletingLastPathComponent()
        }
        if selectedURL.lastPathComponent == "session" { return selectedURL }
        if selectedURL.lastPathComponent == "logs" {
            return selectedURL.appendingPathComponent("session", isDirectory: true)
        }
        return selectedURL.appendingPathComponent("logs/session", isDirectory: true)
    }
    static var utcCalendar: Calendar {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0) ?? .gmt
        return calendar
    }
    static let parseCacheProvider = "mistralVibeMeta-v2"
}
