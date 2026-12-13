import Foundation
import CryptoKit

/// Owns the local ledger off the main actor. Only callers holding an existing folder
/// grant may supply roots; this type never discovers home folders or reads credentials.

// MARK: - ModelUsageLogParser

/// Streaming parser: bounded lines and no tail/file-count truncation. Per-call records
/// survive only as token counts, model, time and hashed identity in the local ledger.
nonisolated enum ModelUsageLogParser {
    static func hash(_ value: String) -> String { SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined() }

    static func read(url: URL, source: LocalModelUsageSource, fileID: String,
                     emit: (ModelUsageCall) throws -> Void) throws -> Int {
        var parser = State(source: source, fileID: fileID)
        return try readLines(url: url) { json in
            if let call = parser.consume(json) { try emit(call) }
        }
    }

    /// Reads one chunk inside its own pool: a long synchronous scan never drains the
    /// caller's pool, so autoreleased chunks would otherwise hold whole files resident.
    static func nextChunk(_ handle: FileHandle, limit: Int = Int.max) throws -> Data? {
        try autoreleasepool { try handle.read(upToCount: min(limit, 512 * 1024)) }
    }

    /// Streams JSON Lines objects; blank lines are skipped and anything else that is
    /// not an object is counted as malformed without stopping the file.
    static func readLines(url: URL, offset: Int = 0, end: Int? = nil,
                          _ handleObject: ([String: Any]) throws -> Void) throws -> Int {
        try readPositionedLines(url: url, offset: offset, end: end) { object, _ in try handleObject(object) }
    }

    static func readPositionedLines(url: URL, offset: Int, end: Int?,
                                    _ handleObject: ([String: Any], Int) throws -> Void) throws -> Int {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        if offset > 0 { try handle.seek(toOffset: UInt64(offset)) }
        var remaining = (end ?? Int.max) - offset
        var buffer = Data(), malformed = 0, skipping = false
        var position = offset
        func consume(_ line: Data) throws {
            guard !line.allSatisfy({ $0 == 32 || $0 == 9 || $0 == 13 }) else { return }
            try autoreleasepool {
                guard let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { malformed += 1; return }
                try handleObject(json, position)
            }
        }
        while remaining > 0, let chunk = try nextChunk(handle, limit: remaining), !chunk.isEmpty {
            remaining -= chunk.count
            try Task.checkCancellation()
            buffer.append(chunk)
            var start = buffer.startIndex
            while let newline = buffer[start...].firstIndex(of: 10) {
                if !skipping { try consume(Data(buffer[start..<newline])) }
                position += newline - start + 1
                skipping = false
                start = buffer.index(after: newline)
            }
            buffer.removeSubrange(buffer.startIndex..<start)
            if buffer.count > 16 * 1024 * 1024 {
                position += buffer.count
                buffer.removeAll(keepingCapacity: false); skipping = true; malformed += 1
            }
        }
        if end != nil && remaining != 0 { throw ModelUsageError.incompleteFile }
        if !skipping { try consume(buffer) }
        return malformed
    }

    nonisolated struct State {
        let source: LocalModelUsageSource
        let fileID: String
        var model = "Unknown model"
        var session = ""
        var previous: [String: Double]?
        var sequence = 0
        private let fractional: ISO8601DateFormatter = {
            let value = ISO8601DateFormatter(); value.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return value
        }()
        private let plain = ISO8601DateFormatter()

        init(source: LocalModelUsageSource, fileID: String) { self.source = source; self.fileID = fileID }

        mutating func consume(_ row: [String: Any]) -> ModelUsageCall? {
            let payload = row["payload"] as? [String: Any] ?? [:]
            if source == .codex {
                if row["type"] as? String == "session_meta" { session = payload["id"] as? String ?? session }
                if row["type"] as? String == "turn_context" { model = cleanModel(payload["model"]) }
            }
            guard let stamp = row["timestamp"] as? String,
                  let timestamp = fractional.date(from: stamp) ?? plain.date(from: stamp) else { return nil }
            if source == .claude {
                guard let message = row["message"] as? [String: Any], let usage = message["usage"] as? [String: Any] else { return nil }
                let counts = ModelTokenCounts(input: number(usage, "input_tokens"), cacheRead: number(usage, "cache_read_input_tokens"),
                    cacheWrite: number(usage, "cache_creation_input_tokens"), output: number(usage, "output_tokens"),
                    reasoning: number(usage["output_tokens_details"] as? [String: Any] ?? [:], "thinking_tokens"))
                guard counts.total > 0 else { return nil }
                let request = row["requestId"] as? String ?? ""
                let messageID = message["id"] as? String ?? ""
                let identity = request.isEmpty && messageID.isEmpty
                    ? "\(fileID)|\(row["uuid"] as? String ?? stamp)" : "\(request)|\(messageID)"
                return ModelUsageCall(id: hash(identity), source: source.rawValue, timestamp: timestamp, model: cleanModel(message["model"]), tokens: counts)
            }
            guard payload["type"] as? String == "token_count", let info = payload["info"] as? [String: Any],
                  let total = info["total_token_usage"] as? [String: Any] else { return nil }
            let keys = ["input_tokens", "cached_input_tokens", "cache_write_input_tokens", "output_tokens", "reasoning_output_tokens", "total_tokens"]
            let current = Dictionary(uniqueKeysWithValues: keys.map { ($0, number(total, $0)) })
            let currentTotal = (current["input_tokens"] ?? 0) + (current["output_tokens"] ?? 0)
            let priorTotal = (previous?["input_tokens"] ?? 0) + (previous?["output_tokens"] ?? 0)
            if previous != nil && currentTotal == priorTotal { return nil }
            var delta = current
            if let last = info["last_token_usage"] as? [String: Any],
               number(last, "input_tokens") + number(last, "output_tokens") > 0 {
                // A resumed/forked rollout can inherit cumulative history in its first
                // event. The last-call vector is authoritative even on that first row.
                delta = Dictionary(uniqueKeysWithValues: keys.map { ($0, number(last, $0)) })
            } else if previous != nil, currentTotal > priorTotal {
                for key in keys { delta[key] = max(0, (current[key] ?? 0) - (previous?[key] ?? 0)) }
            }
            previous = current
            sequence += 1
            let input = delta["input_tokens"] ?? 0
            let cached = min(input, delta["cached_input_tokens"] ?? 0)
            let write = min(max(0, input - cached), delta["cache_write_input_tokens"] ?? 0)
            let output = delta["output_tokens"] ?? 0
            let counts = ModelTokenCounts(input: max(0, input - cached - write), cacheRead: cached, cacheWrite: write,
                output: output, reasoning: min(output, delta["reasoning_output_tokens"] ?? 0))
            guard counts.total > 0 else { return nil }
            let identity = "\(session.isEmpty ? fileID : session)|\(stamp)|\(currentTotal)"
            return ModelUsageCall(id: hash(identity), source: source.rawValue, timestamp: timestamp, model: model, tokens: counts)
        }

        private func number(_ dictionary: [String: Any], _ key: String) -> Double {
            let value = (dictionary[key] as? NSNumber)?.doubleValue ?? 0
            return value.isFinite && value >= 0 ? value : 0
        }
        private func cleanModel(_ value: Any?) -> String {
            guard let raw = value as? String else { return "Unknown model" }
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty ? "Unknown model" : String(name.prefix(256))
        }
    }
}

