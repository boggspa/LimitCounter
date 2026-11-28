import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - ClaudeJSONLUsageRecordReader

struct ClaudeJSONLUsageRecordReader {
    private static let defaultChunkSize = 1024 * 1024

    static func readUsageRecords(
        from url: URL,
        chunkSize: Int = defaultChunkSize,
        maxBytes: Int? = nil,
        parseTimestamp: (String?) -> Date?
    ) throws -> [ClaudeUsageRecord] {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        let endOffset = try handle.seekToEnd()
        let byteLimit = maxBytes.map { UInt64(max(1, $0)) }
        let startOffset = byteLimit.map { endOffset > $0 ? endOffset - $0 : 0 } ?? 0
        try handle.seek(toOffset: startOffset)

        var records: [ClaudeUsageRecord] = []
        var seenUsageKeys = Set<String>()
        var buffer = Data()
        let readSize = max(4096, chunkSize)
        var discardLeadingPartialLine = startOffset > 0

        while let chunk = try handle.read(upToCount: readSize), !chunk.isEmpty {
            buffer.append(chunk)
            if discardLeadingPartialLine {
                guard let newline = buffer.firstIndex(of: 0x0A) else {
                    continue
                }
                buffer.removeSubrange(buffer.startIndex...newline)
                discardLeadingPartialLine = false
            }
            consumeCompleteLines(
                from: &buffer,
                records: &records,
                seenUsageKeys: &seenUsageKeys,
                parseTimestamp: parseTimestamp
            )
        }

        if !discardLeadingPartialLine, !buffer.isEmpty {
            autoreleasepool {
                appendUsageRecord(
                    from: buffer,
                    records: &records,
                    seenUsageKeys: &seenUsageKeys,
                    parseTimestamp: parseTimestamp
                )
            }
        }

        return records
    }

    private static func consumeCompleteLines(
        from buffer: inout Data,
        records: inout [ClaudeUsageRecord],
        seenUsageKeys: inout Set<String>,
        parseTimestamp: (String?) -> Date?
    ) {
        var lineStart = buffer.startIndex

        while lineStart < buffer.endIndex,
              let newline = buffer[lineStart..<buffer.endIndex].firstIndex(of: 0x0A) {
            let lineData = Data(buffer[lineStart..<newline])
            autoreleasepool {
                appendUsageRecord(
                    from: lineData,
                    records: &records,
                    seenUsageKeys: &seenUsageKeys,
                    parseTimestamp: parseTimestamp
                )
            }
            lineStart = buffer.index(after: newline)
        }

        if lineStart > buffer.startIndex {
            buffer.removeSubrange(buffer.startIndex..<lineStart)
        }
    }

    private static func appendUsageRecord(
        from lineData: Data,
        records: inout [ClaudeUsageRecord],
        seenUsageKeys: inout Set<String>,
        parseTimestamp: (String?) -> Date?
    ) {
        guard !lineData.isEmpty,
              let json = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any],
              let timestamp = parseTimestamp(json["timestamp"] as? String) else {
            return
        }

        let usageObject = (json["usage"] as? [String: Any]) ?? (json["message"] as? [String: Any])?["usage"] as? [String: Any]
        guard let usageObject else { return }

        let tokens = tokenCount(from: usageObject)
        guard tokens > 0 else { return }

        // One assistant message spanning several content blocks is written as
        // one row per block, and every row repeats the SAME usage object — a
        // 12-tool-call turn writes 12 rows each restating the whole turn's
        // tokens. requestId + messageId identifies the single API call behind
        // them. The timestamp must stay OUT of the key: those rows differ by
        // sub-second write time, so including it meant the key never matched
        // and each block was billed in full (~2.2x over-count measured against
        // this machine's transcripts).
        let requestID = (json["requestId"] as? String) ?? ""
        let messageID = ((json["message"] as? [String: Any])?["id"] as? String) ?? ""
        let callIdentity = requestID.isEmpty && messageID.isEmpty
            ? "ts:\(timestamp.timeIntervalSince1970)"
            : "\(requestID)|\(messageID)"
        let dedupeKey = "\(callIdentity)|\(Int(tokens))"
        guard seenUsageKeys.insert(dedupeKey).inserted else { return }

        records.append(
            ClaudeUsageRecord(timestamp: timestamp, tokens: tokens, callIdentity: dedupeKey)
        )
    }

    private static func tokenCount(from usage: [String: Any]) -> Double {
        func number(_ key: String) -> Double {
            if let value = usage[key] as? Double { return value }
            if let value = usage[key] as? Int { return Double(value) }
            if let value = usage[key] as? NSNumber { return value.doubleValue }
            return 0
        }

        // Each JSONL line is a single API call, so cache fields are safe to include:
        // they are not repeated across lines and they do count toward Claude Code's rate limits.
        return number("input_tokens")
            + number("output_tokens")
            + number("cache_creation_input_tokens")
            + number("cache_read_input_tokens")
            + number("input_audio_tokens")
            + number("output_audio_tokens")
    }
}

