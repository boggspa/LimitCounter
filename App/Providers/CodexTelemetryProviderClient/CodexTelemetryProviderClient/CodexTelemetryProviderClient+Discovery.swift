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
