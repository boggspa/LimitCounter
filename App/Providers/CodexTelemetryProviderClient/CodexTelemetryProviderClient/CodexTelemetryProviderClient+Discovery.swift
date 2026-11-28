import Foundation
import CryptoKit
import SQLite3

/// Reads local Codex telemetry and metadata.
/// This is a no-API, user-controlled source.

// MARK: - CodexTelemetryProviderClient (extension)

extension CodexTelemetryProviderClient {
    func discoverTelemetryURLs(in root: URL) -> [CodexTelemetryFileInfo] {
        if isRegularFile(root) {
            return [
                CodexTelemetryFileInfo(
                    url: root,
                    modificationDate: fileModificationDate(for: root),
                    fileSize: fileSize(for: root)
                )
            ]
        }

        let candidateURLs = telemetryCandidateURLs(in: root)
        let existing = candidateURLs.compactMap { url -> CodexTelemetryFileInfo? in
            guard fileManager.fileExists(atPath: url.path) else { return nil }
            return CodexTelemetryFileInfo(
                url: url,
                modificationDate: fileModificationDate(for: url),
                fileSize: fileSize(for: url)
            )
        }

        // Session JSONL used to collapse to `prefix(2)` whenever logs_2.sqlite
        // was present, on the assumption SQLite already covered recent
        // activity. It doesn't: the SQLite path emits activity markers with
        // `tokenCount: 0`, so deferring to it meant Codex tokens were read from
        // two files on a day that spans hundreds.
        let sessionFiles = sessionTelemetryURLs(in: root)

        return (existing + sessionFiles).sorted { lhs, rhs in
            lhs.modificationDate > rhs.modificationDate
        }
    }
    func telemetryCandidateURLs(in root: URL) -> [URL] {
        if root.lastPathComponent == "log" {
            let parent = root.deletingLastPathComponent()
            return [
                root.appendingPathComponent("codex-tui.log"),
                root.appendingPathComponent("codex.log"),
                parent.appendingPathComponent("logs_2.sqlite"),
                parent.appendingPathComponent("session_index.jsonl")
            ]
        }

        return [
            root.appendingPathComponent("logs_2.sqlite"),
            root.appendingPathComponent("session_index.jsonl"),
            root.appendingPathComponent("log/codex-tui.log"),
            root.appendingPathComponent("log/codex.log")
        ]
    }
    func sessionTelemetryURLs(in root: URL) -> [CodexTelemetryFileInfo] {
        let sessionsRoot = root.lastPathComponent == "sessions"
            ? root
            : root.appendingPathComponent("sessions")
        guard isDirectory(sessionsRoot) else { return [] }

        let cutoff = Date().addingTimeInterval(-sessionScanLookback)
        guard let enumerator = fileManager.enumerator(
            at: sessionsRoot,
            includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey],
            options: [.skipsHiddenFiles]
        ) else {
            return []
        }

        var results: [CodexTelemetryFileInfo] = []
        for case let url as URL in enumerator where url.pathExtension == "jsonl" {
            guard let values = try? url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]),
                  values.isRegularFile == true else {
                continue
            }
            let modificationDate = values.contentModificationDate ?? fileModificationDate(for: url)
            guard modificationDate >= cutoff else { continue }
            results.append(
                CodexTelemetryFileInfo(
                    url: url,
                    modificationDate: modificationDate,
                    fileSize: values.fileSize ?? fileSize(for: url)
                )
            )
        }
        return Array(
            results
                .sorted { lhs, rhs in
                    if lhs.modificationDate == rhs.modificationDate {
                        return lhs.fileSize < rhs.fileSize
                    }
                    return lhs.modificationDate > rhs.modificationDate
                }
                .prefix(maxSessionTelemetryFiles)
        )
    }
    /// Cap how much we'll backfill per fetch. Each session file reads up
    /// to `maxSessionTelemetryBytes` (1 MB) so 80 files ≈ 80 MB tops —
    /// large enough to clear a typical multi-week gap in 1-2 fetches,
    /// small enough to keep the first post-deploy refresh under a few
    /// seconds. Once the persisted snapshot has events for every day in
    /// the 30-day window, this returns [] and goes quiet.
    static let maxBackfillFilesPerFetch = 80
    /// Returns session JSONL files for dates that have NO events in the
    /// currently-persisted Codex snapshot, so we can fill the gap left
    /// by Codex CLI's short SQLite retention. Ordered newest-first so
    /// the most recently missed days backfill first.
    ///
    /// Why "missing dates" rather than always scanning everything: the
    /// 30-day session-file pool can be 7+ GB on heavy users. Reading
    /// all of it on every refresh is unworkable. But dates that already
    /// have events in the snapshot don't need re-scanning — their
    /// buckets are durably persisted by `SyncCoordinator`'s history
    /// merge. So after a one-shot backfill, this stays a no-op.
    func backfillSessionTelemetryURLs(in root: URL, now: Date) -> [CodexTelemetryFileInfo] {
        let sessionsRoot = root.lastPathComponent == "sessions"
            ? root
            : root.appendingPathComponent("sessions")
        guard isDirectory(sessionsRoot) else { return [] }

        let calendar = Calendar.current
        let today = calendar.startOfDay(for: now)

        // Days already covered by the persisted snapshot — those don't
        // need re-scanning. Coverage means TOKENS, not merely events: the
        // SQLite path contributes activity markers carrying `tokenCount: 0`,
        // so counting any event as coverage let a zero-token marker mark a day
        // as done and permanently suppress the backfill that would have found
        // that day's actual usage.
        let datesWithEvents = Set(
            previousEvents()
                .filter { ($0.tokens ?? 0) > 0 }
                .map { calendar.startOfDay(for: $0.timestamp) }
        )

        // Walk the 30-day window newest-first, collecting session files
        // for each missing day. Stop once we hit the per-fetch file
        // budget so a heavy backfill doesn't blow out the fetch timeout.
        let dateFormatter = DateFormatter()
        dateFormatter.calendar = calendar
        dateFormatter.dateFormat = "yyyy/MM/dd"
        dateFormatter.timeZone = calendar.timeZone

        var collected: [CodexTelemetryFileInfo] = []

        for daysAgo in 0..<30 {
            guard collected.count < Self.maxBackfillFilesPerFetch,
                  let targetDate = calendar.date(byAdding: .day, value: -daysAgo, to: today) else {
                continue
            }
            if datesWithEvents.contains(targetDate) { continue }

            let folderPath = dateFormatter.string(from: targetDate)
            let folderURL = sessionsRoot.appendingPathComponent(folderPath)
            guard isDirectory(folderURL) else { continue }

            let folderContents = (try? fileManager.contentsOfDirectory(
                at: folderURL,
                includingPropertiesForKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
            )) ?? []

            for url in folderContents where url.pathExtension == "jsonl" {
                if collected.count >= Self.maxBackfillFilesPerFetch { break }
                guard let values = try? url.resourceValues(
                    forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
                ), values.isRegularFile == true else { continue }
                collected.append(
                    CodexTelemetryFileInfo(
                        url: url,
                        modificationDate: values.contentModificationDate ?? fileModificationDate(for: url),
                        fileSize: values.fileSize ?? fileSize(for: url)
                    )
                )
            }
        }

        return collected
    }
    func fileModificationDate(for url: URL) -> Date {
        (try? fileManager.attributesOfItem(atPath: url.path)[.modificationDate] as? Date) ?? .distantPast
    }
    func fileSize(for url: URL) -> Int {
        guard let value = try? fileManager.attributesOfItem(atPath: url.path)[.size] else {
            return 0
        }
        if let size = value as? Int {
            return size
        }
        if let size = value as? NSNumber {
            return size.intValue
        }
        return 0
    }
    func isSessionTelemetryURL(_ url: URL) -> Bool {
        url.pathExtension == "jsonl" && url.pathComponents.contains("sessions")
    }
    func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return false
        }
        return isDirectory.boolValue
    }
    func isRegularFile(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return false
        }
        return !isDirectory.boolValue
    }
    func resolvedTelemetryRootURL(credentials: ProviderCredential?) -> URL {
        if let path = credentials?.customEndpoint, !path.isEmpty {
            return URL(fileURLWithPath: path)
        }
        #if os(macOS)
        // `homeDirectoryForCurrentUser` returns the sandbox container in a
        // sandboxed app, so we strip the container suffix from NSHomeDirectory
        // to reach the real `~`. The actual file read still requires a
        // security-scoped bookmark — but this gives auto-discovery and
        // bookmark resolution a sane default to fall back on.
        let homePath = NSHomeDirectory()
        let realHomePath: String
        if let containerRange = homePath.range(of: "/Library/Containers/") {
            realHomePath = String(homePath[..<containerRange.lowerBound])
        } else {
            realHomePath = homePath
        }
        return URL(fileURLWithPath: realHomePath).appendingPathComponent(".codex")
        #else
        return FileManager.default.temporaryDirectory // Fallback for iOS
        #endif
    }
    func telemetryBookmarkData(from credentials: ProviderCredential?) -> Data? {
        if let bookmarkData = credentials?.bookmarkData {
            return bookmarkData
        }

        guard let encoded = credentials?.extraFields?["bookmarkData"] else {
            return nil
        }
        return Data(base64Encoded: encoded)
    }
}
