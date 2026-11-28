import Foundation

/// Reads local Gemini CLI history and metadata from the user's machine.
/// This is a no-API, user-controlled source that turns session files into
/// normalized usage snapshots.
///
/// Request Quotas (based on Gemini CLI documentation):
/// - OAuth Personal (Google account): 1,000 requests/day
/// - API Key (free tier): 250 requests/day (Flash model only)
/// - Vertex AI Express: varies by account

// MARK: - GeminiLocalStateReader (extension)

extension GeminiLocalStateReader {
    /// Modern Gemini CLI writes session files as `.jsonl` (line-delimited
    /// JSON: one session-metadata line followed by per-message lines).
    /// Older versions wrote a single `.json` object. We accept both so
    /// the cache invalidates correctly when new sessions land — without
    /// this, only `.json` mtimes were tracked and the cache stuck on the
    /// last `.json` file's date indefinitely once the CLI switched
    /// formats.
    static func isGeminiSessionFile(_ url: URL) -> Bool {
        let ext = url.pathExtension.lowercased()
        return ext == "json" || ext == "jsonl"
    }
    func getLatestFileModificationDate(rootURL: URL) -> Date {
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
}
