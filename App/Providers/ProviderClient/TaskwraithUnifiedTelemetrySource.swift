import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif

// MARK: - TaskWraith Unified Telemetry Source

/// Reads TaskWraith's unified usage telemetry (`usage.json`) and emits
/// per-provider `UsageEvent` records.
///
/// TaskWraith maintains a JSON array at
/// `~/Library/Application Support/taskwraith/usage.json` that records every
/// chat/run across providers — Kimi, Gemini, Codex, Claude — in a clean
/// structured form. This is a richer signal than per-provider local
/// scanners for users who drive activity through TaskWraith, since one
/// file aggregates everything.
enum AGBenchUsageReader {
    private static let usageFileRelativePath = "usage.json"
    private static let maximumUsageFileBytes = 32 * 1_024 * 1_024

    /// A `usage.json` record with a provider and a timestamp; records without
    /// either are never events for any provider.
    private struct Row {
        let provider: String
        let timestamp: Date
        let totalTokens: Double?
        let model: String?
    }

    /// The last parsed version of `usage.json`. TaskWraith rewrites the file
    /// only when a run finishes, yet Claude, Codex and Kimi each re-parsed
    /// all of it on every refresh.
    private static let parsedRowsLock = NSLock()
    private static var parsedRows: (path: String, modifiedAt: Date, size: Int, rows: [Row])?

    /// Returns recent `UsageEvent`s drawn from `usage.json` for the
    /// given provider key. Provider keys match TaskWraith's internal naming
    /// (`"kimi"`, `"gemini"`, `"codex"`, `"claude"`), not our
    /// `ProviderID.rawValue`.
    ///
    /// Returns `[]` on any failure (file missing, JSON malformed,
    /// sandbox denial). Failures log to console so they surface without
    /// breaking the calling provider's fetch.
    static func events(
        forProviderKey providerKey: String,
        rootURL: URL,
        retentionDays: Int = 35,
        now: Date = Date()
    ) -> [UsageEvent] {
        let fileURL = resolveUsageFileURL(rootURL: rootURL)
        guard FileManager.default.fileExists(atPath: fileURL.path) else {
            print("[AGBenchReader] usage.json not found at \(fileURL.path)")
            return []
        }

        guard let values = try? fileURL.resourceValues(
                forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
              ),
              values.isRegularFile == true,
              let fileSize = values.fileSize,
              fileSize >= 0,
              fileSize <= maximumUsageFileBytes else {
            print("[AGBenchReader] Read failed for \(fileURL.path) (sandbox / permissions?)")
            return []
        }

        let rows: [Row]
        switch parsedRows(of: fileURL, modifiedAt: values.contentModificationDate, size: fileSize) {
        case .unreadable:
            print("[AGBenchReader] Read failed for \(fileURL.path) (sandbox / permissions?)")
            return []
        case .unexpectedShape:
            print("[AGBenchReader] usage.json had unexpected shape (not a top-level array)")
            return []
        case .rows(let parsed):
            rows = parsed
        }

        let horizon = now.addingTimeInterval(-Double(retentionDays) * 24 * 60 * 60)
        let normalizedKey = providerKey.lowercased()
        var events: [UsageEvent] = []
        events.reserveCapacity(rows.count)

        for row in rows where row.provider == normalizedKey && row.timestamp >= horizon {
            let totalTokens = row.totalTokens ?? 0
            // Some records carry tokens == 0 (e.g. a run that failed
            // before producing output); we still emit the event with
            // tokens=nil so it shows up on the heatmap as an activity
            // marker without inflating token totals.
            let tokens: Double? = totalTokens > 0 ? totalTokens : nil
            let model = row.model ?? providerKey

            events.append(
                UsageEvent(
                    timestamp: row.timestamp,
                    tokens: tokens,
                    model: model,
                    type: .message
                )
            )
        }

        print("[AGBenchReader] Loaded \(events.count) events for provider '\(providerKey)' from \(fileURL.lastPathComponent)")
        return events
    }

    private enum ParsedRows {
        case unreadable
        case unexpectedShape
        case rows([Row])
    }

    /// The file's rows, parsed only when it has changed since the last call.
    private static func parsedRows(of fileURL: URL, modifiedAt: Date?, size: Int) -> ParsedRows {
        parsedRowsLock.lock()
        let memo = parsedRows
        parsedRowsLock.unlock()
        if let memo, let modifiedAt,
           memo.path == fileURL.path, memo.modifiedAt == modifiedAt, memo.size == size {
            return .rows(memo.rows)
        }

        guard let data = try? Data(contentsOf: fileURL, options: .mappedIfSafe) else { return .unreadable }
        guard let records = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return .unexpectedShape
        }
        var rows: [Row] = []
        rows.reserveCapacity(records.count)
        for record in records {
            guard let provider = (record["provider"] as? String)?.lowercased(),
                  // Timestamps are Unix epoch milliseconds.
                  let timestampMs = numericValue(record["timestamp"]) else { continue }
            rows.append(
                Row(
                    provider: provider,
                    timestamp: Date(timeIntervalSince1970: timestampMs / 1000),
                    totalTokens: numericValue(record["totalTokens"]),
                    model: record["model"] as? String
                )
            )
        }

        if let modifiedAt {
            parsedRowsLock.lock()
            parsedRows = (fileURL.path, modifiedAt, size, rows)
            parsedRowsLock.unlock()
        }
        return .rows(rows)
    }

    /// Resolves the user-bookmarked root URL into the actual
    /// `usage.json` path. Accepts either:
    ///   - A bookmark on the TaskWraith app-support directory (we append
    ///     `usage.json`).
    ///   - A bookmark directly on `usage.json`.
    private static func resolveUsageFileURL(rootURL: URL) -> URL {
        if rootURL.lastPathComponent == usageFileRelativePath {
            return rootURL
        }
        return rootURL.appendingPathComponent(usageFileRelativePath)
    }

    private static func numericValue(_ value: Any?) -> Double? {
        if let v = value as? Double { return v }
        if let v = value as? Int { return Double(v) }
        if let v = value as? NSNumber { return v.doubleValue }
        if let v = value as? String { return Double(v) }
        return nil
    }

    /// Convenience wrapper: resolves the bookmark, opens scoped access,
    /// parses events, tears scoped access down. Most callers should
    /// use this rather than stitching the pieces together.
    static func loadEvents(forProviderKey providerKey: String) -> [UsageEvent] {
        guard let scoped = AGBenchBookmarkStore.startAccess() else {
            return []
        }
        defer { scoped.stop() }
        return events(forProviderKey: providerKey, rootURL: scoped.url)
    }
}

/// Persists a single user-granted security-scoped bookmark to the
/// TaskWraith data directory. Stored in `UserDefaults` under the legacy fixed
/// key so existing grants continue to work
/// rather than the per-provider `ProviderCredential` keychain because
/// the same bookmark is consumed by multiple providers (Kimi, Codex,
/// Gemini, Claude).
enum AGBenchBookmarkStore {
    private static let defaultsKey = "agbenchBookmarkData"

    static var hasBookmark: Bool {
        UserDefaults.standard.data(forKey: defaultsKey) != nil
    }

    static var suggestedDataDirectory: URL {
        #if os(macOS)
        let applicationSupport = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Application Support", isDirectory: true)
        let taskWraith = applicationSupport.appendingPathComponent("taskwraith", isDirectory: true)
        if FileManager.default.fileExists(atPath: taskWraith.path) {
            return taskWraith
        }
        return applicationSupport.appendingPathComponent("agbench", isDirectory: true)
        #else
        return FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.temporaryDirectory
        #endif
    }

    @discardableResult
    static func save(url: URL) -> Bool {
        #if os(macOS)
        do {
            let bookmark = try url.bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            )
            UserDefaults.standard.set(bookmark, forKey: defaultsKey)
            print("[AGBenchBookmark] Saved bookmark for \(url.path)")
            return true
        } catch {
            print("[AGBenchBookmark] Failed to create bookmark for \(url.path): \(error)")
            return false
        }
        #else
        return false
        #endif
    }

    static func clear() {
        UserDefaults.standard.removeObject(forKey: defaultsKey)
    }

    /// Resolves the saved bookmark and starts security-scoped access.
    /// Returns the URL plus a closure to release access (caller MUST
    /// invoke). Returns `nil` if no bookmark or unresolvable.
    static func startAccess() -> (url: URL, stop: () -> Void)? {
        guard let bookmark = UserDefaults.standard.data(forKey: defaultsKey) else {
            return nil
        }

        #if os(macOS)
        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: bookmark,
            options: .withSecurityScope,
            bookmarkDataIsStale: &isStale
        ) else {
            print("[AGBenchBookmark] Failed to resolve bookmark — user may need to re-grant access")
            return nil
        }

        if isStale {
            print("[AGBenchBookmark] Bookmark is stale (path moved?) — events may still load but a re-grant is recommended")
        }

        let didStart = url.startAccessingSecurityScopedResource()
        return (url, {
            if didStart { url.stopAccessingSecurityScopedResource() }
        })
        #else
        return nil
        #endif
    }
}

