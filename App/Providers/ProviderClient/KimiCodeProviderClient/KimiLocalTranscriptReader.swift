import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - KimiLocalTranscriptReader

/// Reads Kimi CLI's local transcript files (`wire.jsonl`) and emits one
/// `UsageEvent` per assistant turn so the activity heatmap can render Kimi
/// activity alongside the API-fetched quota meters. Best-effort: returns []
/// when the sandbox denies access to the transcripts root.
enum KimiLocalTranscriptReader {
    /// Heatmap window — only files modified within this lookback are scanned.
    private static let lookback: TimeInterval = 30 * 24 * 60 * 60
    /// Cap to keep parse time bounded on heavy users.
    private static let maxFiles = 80
    private static let maxEventsPerFile = 500
    /// Heatmap rows are 2-hour wide, matching `ClaudeHeatmapEventBucketer`.
    /// Aggregating per-turn events into per-bucket totals (a) avoids
    /// crowding 50+ messages into one cell with no visible benefit and
    /// (b) gives us a stable cross-fetch content fingerprint via the
    /// bucket's wall-clock start time. Same shape Claude uses.
    private static let bucketHours = 2
    private static let parseCacheProvider = "kimiWire"

    /// One `StatusUpdate`: when the turn completed and the tokens it reported
    /// (nil when it reported none).
    private struct Turn: Codable {
        let timestamp: TimeInterval
        let tokens: Double?

        enum CodingKeys: String, CodingKey {
            case timestamp = "t"
            case tokens = "k"
        }
    }

    /// Returns recent `UsageEvent`s found under `kimiRootURL/sessions/**/wire.jsonl`,
    /// aggregated into 2-hour heatmap buckets for visual consistency with Claude.
    /// Caller is responsible for any security-scoped access bracketing.
    static func loadEvents(kimiRootURL: URL, parseCache: TelemetryParseCache = .shared) -> [UsageEvent] {
        let sessionsRoot = kimiRootURL.lastPathComponent == "sessions"
            ? kimiRootURL
            : kimiRootURL.appendingPathComponent("sessions")

        let fileManager = FileManager.default
        guard fileManager.fileExists(atPath: sessionsRoot.path) else {
            print("[KimiProvider] Local scan: sessions root not found at \(sessionsRoot.path)")
            return []
        }

        let cutoff = Date().addingTimeInterval(-lookback)
        let resourceKeys: Set<URLResourceKey> = [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        guard let enumerator = fileManager.enumerator(
            at: sessionsRoot,
            includingPropertiesForKeys: Array(resourceKeys),
            options: [.skipsHiddenFiles]
        ) else {
            print("[KimiProvider] Local scan: enumeration failed for \(sessionsRoot.path) (sandbox/permission?)")
            return []
        }

        var wireFiles: [(url: URL, modified: Date, size: Int)] = []
        for case let url as URL in enumerator where url.lastPathComponent == "wire.jsonl" {
            guard let values = try? url.resourceValues(forKeys: resourceKeys),
                  values.isRegularFile == true else { continue }
            let mtime = values.contentModificationDate ?? .distantPast
            guard mtime >= cutoff else { continue }
            wireFiles.append((url, mtime, values.fileSize ?? 0))
        }
        wireFiles.sort { $0.modified > $1.modified }
        let scanList = wireFiles.prefix(maxFiles)

        if wireFiles.isEmpty {
            print("[KimiProvider] Local scan: 0 wire.jsonl files under \(sessionsRoot.path) within 30-day window")
            return []
        }

        // Only the session being written to changes between refreshes; the
        // rest are served from the cache instead of being re-read whole.
        parseCache.prune(provider: parseCacheProvider, keepingNewest: maxFiles * 3)
        defer { parseCache.persist() }

        var turns: [Turn] = []
        for file in scanList {
            if let cached = parseCache.value(
                [Turn].self,
                provider: parseCacheProvider,
                path: file.url.path,
                modifiedAt: file.modified,
                size: file.size
            ) {
                turns.append(contentsOf: cached)
                continue
            }
            guard let parsed = parseWireJSONL(at: file.url) else { continue }
            parseCache.store(
                parsed,
                provider: parseCacheProvider,
                path: file.url.path,
                modifiedAt: file.modified,
                size: file.size
            )
            turns.append(contentsOf: parsed)
        }

        let bucketed = bucketEvents(turns)

        if let oldest = bucketed.map(\.timestamp).min(),
           let newest = bucketed.map(\.timestamp).max() {
            print("[KimiProvider] Local scan: \(scanList.count) file(s), \(turns.count) turns -> \(bucketed.count) heatmap buckets (oldest=\(oldest) newest=\(newest))")
        } else {
            print("[KimiProvider] Local scan: \(scanList.count) file(s) scanned but produced 0 heatmap buckets (no parseable StatusUpdate lines)")
        }

        return bucketed
    }

    /// Collapses per-turn records into 2-hour `.bucket` events
    /// keyed by local-time bucket start. Sums token counts within each
    /// bucket. Mirrors `ClaudeHeatmapEventBucketer`. The model field
    /// stays "Kimi" so `guessProviderFromModel` resolves correctly when
    /// the heatmap renders.
    private static func bucketEvents(_ turns: [Turn]) -> [UsageEvent] {
        guard !turns.isEmpty else { return [] }
        let calendar = Calendar.current
        var totals: [Date: Double] = [:]

        for turn in turns {
            let bucketStart = bucketStart(for: Date(timeIntervalSince1970: turn.timestamp), calendar: calendar)
            totals[bucketStart, default: 0] += turn.tokens ?? 0
        }

        return totals
            .compactMap { bucketStart, tokens -> UsageEvent? in
                guard tokens > 0 else {
                    // Zero-token bucket: still surface as an activity
                    // marker so the heatmap shows Kimi was used in that
                    // window, even when token counts weren't reported.
                    return UsageEvent(
                        timestamp: bucketStart,
                        tokens: nil,
                        model: "Kimi",
                        type: .bucket
                    )
                }
                return UsageEvent(
                    timestamp: bucketStart,
                    tokens: tokens,
                    model: "Kimi",
                    type: .bucket
                )
            }
            .sorted { $0.timestamp > $1.timestamp }
    }

    private static func bucketStart(for date: Date, calendar: Calendar) -> Date {
        let dayStart = calendar.startOfDay(for: date)
        let hour = calendar.component(.hour, from: date)
        let bucketIndex = max(0, min(11, hour / bucketHours))
        return calendar.date(byAdding: .hour, value: bucketIndex * bucketHours, to: dayStart)
            ?? dayStart.addingTimeInterval(Double(bucketIndex * bucketHours * 3600))
    }

    /// Parses one `wire.jsonl` file. Emits a single turn per
    /// `StatusUpdate` line — that's the message Kimi CLI writes once per
    /// completed turn, and it contains the authoritative token counts.
    /// Nil when the file cannot be read, which is retried next scan.
    private static func parseWireJSONL(at url: URL) -> [Turn]? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        // A file that is not UTF-8 throughout has always yielded nothing.
        guard String(data: data, encoding: .utf8) != nil else { return [] }

        var turns: [Turn] = []
        turns.reserveCapacity(64)

        for rawLine in lines(in: data) {
            if turns.count >= maxEventsPerFile { break }
            guard let json = jsonObject(inLine: rawLine) else { continue }

            guard let tsValue = json["timestamp"],
                  let timestampSec = JSONValueParsing.numericValue(tsValue) else { continue }

            guard let message = json["message"] as? [String: Any],
                  let type = message["type"] as? String,
                  type == "StatusUpdate",
                  let payload = message["payload"] as? [String: Any] else {
                continue
            }

            let tokenUsage = payload["token_usage"] as? [String: Any]
            let inputOther     = JSONValueParsing.numericValue(tokenUsage?["input_other"]) ?? 0
            let output         = JSONValueParsing.numericValue(tokenUsage?["output"]) ?? 0
            let cacheRead      = JSONValueParsing.numericValue(tokenUsage?["input_cache_read"]) ?? 0
            let cacheCreation  = JSONValueParsing.numericValue(tokenUsage?["input_cache_creation"]) ?? 0
            let totalTokens    = inputOther + output + cacheRead + cacheCreation

            turns.append(Turn(timestamp: timestampSec, tokens: totalTokens > 0 ? totalTokens : nil))
        }
        return turns
    }

    /// The file's non-empty lines, split where `String.split(separator: "\n")`
    /// splits its text: at each LF, except one that ends a CR LF pair, which
    /// is a single Character. Scanning bytes avoids walking the file
    /// Character by Character.
    static func lines(in data: Data) -> [Data] {
        var lines: [Data] = []
        data.withUnsafeBytes { bytes in
            var lineStart = 0
            for index in 0..<bytes.count where bytes[index] == 0x0A {
                guard index == 0 || bytes[index - 1] != 0x0D else { continue }
                if index > lineStart {
                    lines.append(data[(data.startIndex + lineStart)..<(data.startIndex + index)])
                }
                lineStart = index + 1
            }
            if bytes.count > lineStart {
                lines.append(data[(data.startIndex + lineStart)..<data.endIndex])
            }
        }
        return lines
    }

    /// Parses a line's raw bytes; a line the parser rejects as it stands takes
    /// the trimmed-String path, which decides exactly as it always has.
    private static func jsonObject(inLine line: Data) -> [String: Any]? {
        if let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
            return json
        }
        let trimmed = String(decoding: line, as: UTF8.self).trimmingCharacters(in: .whitespaces)
        guard !trimmed.isEmpty, let lineData = trimmed.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: lineData) as? [String: Any]
    }

}

