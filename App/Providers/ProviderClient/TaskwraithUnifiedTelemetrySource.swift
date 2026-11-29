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


