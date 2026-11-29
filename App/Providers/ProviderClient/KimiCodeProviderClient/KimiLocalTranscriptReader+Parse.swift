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
extension KimiLocalTranscriptReader {

    /// Collapses per-turn records into 2-hour `.bucket` events
    /// keyed by local-time bucket start. Sums token counts within each
    /// bucket. Mirrors `ClaudeHeatmapEventBucketer`. The model field
    /// stays "Kimi" so `guessProviderFromModel` resolves correctly when
    /// the heatmap renders.
    static func bucketEvents(_ turns: [Turn]) -> [UsageEvent] {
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
    static func bucketStart(for date: Date, calendar: Calendar) -> Date {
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
    static func parseWireJSONL(at url: URL) -> [Turn]? {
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
}
