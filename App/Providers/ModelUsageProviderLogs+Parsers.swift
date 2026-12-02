import Foundation

/// Streams the object elements of one JSON array without holding the document:
/// the top-level array when `key` is nil, otherwise the array stored under `key` in
/// the top-level object. Checkpoints and chat documents can exceed 100 MB, and one
/// chat message can embed a 20 MB attachment, so a string longer than
/// `maximumStringBytes` reaches the decoder empty; usage fields are never that long.

// MARK: - GrokUsageParser

/// Grok Build CLI `sessions/<project>/<session>/usage.json`: one record per model per
/// turn with its API call count. Input includes cached reads and cache creation.
nonisolated enum GrokUsageParser {
    static func read(url: URL, fileID: String, emit: (ModelUsageCall) throws -> Void) throws -> Int {
        let times = ModelUsageTimestamps()
        let directoryName = url.deletingLastPathComponent().lastPathComponent
        let sessionID = UUID(uuidString: directoryName)?.uuidString ?? fileID
        return try JSONArrayObjectStream.read(url: url, key: "turns") { turn in
            for call in calls(from: turn, fileID: sessionID, times: times) { try emit(call) }
        }
    }

    static func calls(from turn: [String: Any], fileID: String, times: ModelUsageTimestamps) -> [ModelUsageCall] {
        guard let ended = times.date(turn["endedAt"]) else { return [] }
        let turnNumber = (turn["turnNumber"] as? NSNumber)?.intValue ?? Int(ended.timeIntervalSince1970)
        let perModel = (turn["modelUsage"] as? [String: Any])?.compactMapValues { $0 as? [String: Any] } ?? [:]
        let usages = perModel.isEmpty ? [(TaskWraithUsageParser.text(turn["primaryModelId"]) ?? "Unknown model", turn)] : perModel.map { ($0.key, $0.value) }
        return usages.sorted { $0.0 < $1.0 }.compactMap { model, usage in
            let number = { TaskWraithUsageParser.number(usage[$0]) ?? 0 }
            let input = number("inputTokens"), output = number("outputTokens")
            let cacheRead = min(input, number("cachedReadTokens")), cacheWrite = min(input - cacheRead, number("cacheCreationTokens"))
            let tokens = ModelTokenCounts(input: input - cacheRead - cacheWrite, cacheRead: cacheRead, cacheWrite: cacheWrite,
                output: output, reasoning: min(output, number("reasoningTokens")),
                unsplit: max(0, number("totalTokens") - input - output))
            guard tokens.total > 0 else { return nil }
            return ModelUsageCall(id: ModelUsageLogParser.hash("grok|\(fileID)|\(turnNumber)|\(model)"), source: LocalModelUsageSource.grok.rawValue,
                timestamp: ended, model: String(model.prefix(256)), tokens: tokens, calls: Int(number("modelCalls")))
        }
    }
}


// MARK: - GeminiChatParser

/// Gemini CLI chats under `tmp/<project>/chats/`: whole JSON documents or JSON Lines.
/// Each model message is one API response. `input` includes `cached`; `tool` prompt
/// tokens bill as input and `thoughts` as output, so the reported total reconciles.
nonisolated enum GeminiChatParser {
    static func read(url: URL, fileID: String, emit: (ModelUsageCall) throws -> Void) throws -> Int {
        let times = ModelUsageTimestamps()
        let consume: ([String: Any]) throws -> Void = { message in
            if let call = call(from: message, fileID: fileID, times: times) { try emit(call) }
        }
        return url.pathExtension == "jsonl"
            ? try ModelUsageLogParser.readLines(url: url, consume)
            : try JSONArrayObjectStream.read(url: url, key: "messages", consume)
    }

    static func call(from message: [String: Any], fileID: String, times: ModelUsageTimestamps) -> ModelUsageCall? {
        guard let usage = message["tokens"] as? [String: Any], let timestamp = times.date(message["timestamp"]) else { return nil }
        let number = { TaskWraithUsageParser.number(usage[$0]) ?? 0 }
        let prompt = number("input"), cached = min(prompt, number("cached")), thoughts = number("thoughts")
        var tokens = ModelTokenCounts(input: prompt - cached + number("tool"), cacheRead: cached,
            output: number("output") + thoughts, reasoning: thoughts)
        tokens.unsplit = max(0, number("total") - tokens.total)
        guard tokens.total > 0 else { return nil }
        let identity = TaskWraithUsageParser.text(message["id"]) ?? "\(fileID)|\(timestamp.timeIntervalSince1970)"
        return ModelUsageCall(id: ModelUsageLogParser.hash("gemini|\(identity)"), source: LocalModelUsageSource.gemini.rawValue,
            timestamp: timestamp, model: String((TaskWraithUsageParser.text(message["model"]) ?? "Unknown model").prefix(256)), tokens: tokens)
    }
}


// MARK: - MistralVibeSessionParser

/// Mistral Vibe `logs/session/<session>/meta.json`: the Mistral API's reported totals for
/// a whole session, the only granularity Vibe keeps, dated at the session's start.
/// Prompt tokens include cached reads; sessions from before Vibe reported cached tokens
/// keep their prompt unsplit. `steps` counts agent steps, not API calls, so each session
/// is a run with an unreported call count.
nonisolated enum MistralVibeSessionParser {
    static func read(url: URL, fileID: String, emit: (ModelUsageCall) throws -> Void) throws -> Int {
        let data = try Data(contentsOf: url)
        guard let session = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return 1 }
        if let call = call(from: session, fileID: fileID, times: ModelUsageTimestamps()) { try emit(call) }
        return 0
    }

    static func call(from session: [String: Any], fileID: String, times: ModelUsageTimestamps) -> ModelUsageCall? {
        guard let stats = session["stats"] as? [String: Any],
              let started = times.date(session["start_time"]) ?? times.date(session["end_time"]) else { return nil }
        let prompt = TaskWraithUsageParser.number(stats["session_prompt_tokens"]) ?? 0
        var tokens = ModelTokenCounts(output: TaskWraithUsageParser.number(stats["session_completion_tokens"]) ?? 0)
        if let cached = TaskWraithUsageParser.number(stats["session_cached_tokens"]) {
            tokens.cacheRead = min(prompt, cached)
            tokens.input = prompt - tokens.cacheRead
        } else {
            tokens.unsplit = prompt
        }
        guard tokens.total > 0 else { return nil }
        let model = TaskWraithUsageParser.text((session["config"] as? [String: Any])?["active_model"]) ?? "Unknown model"
        let identity = TaskWraithUsageParser.text(session["session_id"]) ?? fileID
        return ModelUsageCall(id: ModelUsageLogParser.hash("mistral|\(identity)"), source: LocalModelUsageSource.mistral.rawValue,
            timestamp: started, model: String(model.prefix(256)), tokens: tokens, calls: 0)
    }
}


// MARK: - KimiWireParser

/// Kimi CLI `sessions/**/wire.jsonl`, one record per API step in either format:
/// Kimi Code's `usage.record` (millisecond time, model alias such as `kimi-code/k3`)
/// or the older CLI's `StatusUpdate`, which names no model, so none is assumed.
/// Kimi Code's migration copied old sessions without their usage, so each folder
/// holds only its own era.
nonisolated enum KimiWireParser {
    static func read(url: URL, fileID: String, emit: (ModelUsageCall) throws -> Void) throws -> Int {
        var line = 0
        return try ModelUsageLogParser.readLines(url: url) { row in
            line += 1
            if let call = call(from: row, fileID: fileID, line: line) { try emit(call) }
        }
    }

    static func call(from row: [String: Any], fileID: String, line: Int) -> ModelUsageCall? {
        let usage: [String: Any], seconds: Double, model: String, identity: String
        let keys: (input: String, cacheRead: String, cacheWrite: String)
        if row["type"] as? String == "usage.record" {
            // Only per-request "turn" records are known; another scope could be a sum.
            guard (row["usageScope"] as? String ?? "turn") == "turn", let values = row["usage"] as? [String: Any],
                  let milliseconds = TaskWraithUsageParser.number(row["time"]), milliseconds > 0 else { return nil }
            usage = values; seconds = milliseconds / 1000
            model = String((TaskWraithUsageParser.text(row["model"]) ?? "Unknown model").prefix(256))
            identity = "\(fileID)|\(line)"
            keys = ("inputOther", "inputCacheRead", "inputCacheCreation")
        } else {
            guard let message = row["message"] as? [String: Any], message["type"] as? String == "StatusUpdate",
                  let payload = message["payload"] as? [String: Any], let values = payload["token_usage"] as? [String: Any],
                  let stamp = TaskWraithUsageParser.number(row["timestamp"]), stamp > 0 else { return nil }
            usage = values; seconds = stamp; model = "Unknown model"
            identity = TaskWraithUsageParser.text(payload["message_id"]) ?? "\(fileID)|\(line)"
            keys = ("input_other", "input_cache_read", "input_cache_creation")
        }
        let number = { TaskWraithUsageParser.number(usage[$0]) ?? 0 }
        let tokens = ModelTokenCounts(input: number(keys.input), cacheRead: number(keys.cacheRead),
            cacheWrite: number(keys.cacheWrite), output: number("output"))
        guard tokens.total > 0 else { return nil }
        return ModelUsageCall(id: ModelUsageLogParser.hash("kimi|\(identity)"), source: LocalModelUsageSource.kimi.rawValue,
            timestamp: Date(timeIntervalSince1970: seconds), model: model, tokens: tokens)
    }
}


// MARK: - TaskWraithUsageParser

/// TaskWraith's usage store: a `usage.json` checkpoint plus JSON Lines journal and
/// archive artifacts. `id` is TaskWraith's own idempotency key across all three.
/// Records of runs that a transcript also covers are dropped when rolling up; see
/// `ModelUsageAggregation.coverageKey(ofRunsFrom:model:)`.
nonisolated enum TaskWraithUsageParser {
    static let files = ["usage.json", "usage-journal.jsonl", "usage-archive.jsonl"]
    /// TaskWraith runs Codex and Kimi with private homes inside its data folder. Their
    /// transcripts itemise every call, where a Codex run record keeps only the last
    /// request and a Kimi record is a character estimate.
    static let privateHomes = [(folder: "codex-home", provider: "codex"), (folder: "kimi-acp-seats-v2", provider: "kimi")]
    /// Providers whose TaskWraith runs report no usage, so TaskWraith projects it from
    /// characters. Records written by its renderer lose the `estimated` flag; an
    /// estimate never itemises cache tokens, while these providers' own counts do.
    static let projectedProviders: Set<String> = ["grok", "kimi", "mistral", "devin"]

    /// The provider whose private TaskWraith home holds this transcript, if any.
    static func transcriptProvider(_ url: URL) -> String? {
        privateHomes.first { url.pathComponents.contains($0.folder) }?.provider
    }

    /// A call from a private TaskWraith transcript, filed under TaskWraith with the
    /// provider namespace its run records use.
    static func transcript(_ call: ModelUsageCall, provider: String) -> ModelUsageCall {
        var copy = call
        copy.source = LocalModelUsageSource.taskwraith.rawValue
        copy.model = String("\(provider)/\(call.model)".prefix(256))
        copy.rateModel = call.rateModel.map { String("\(provider)/\($0)".prefix(256)) }
        return copy
    }

    static func read(url: URL, fileID: String, emit: (ModelUsageCall) throws -> Void) throws -> Int {
        let consume: ([String: Any]) throws -> Void = { record in
            if let call = call(from: record, fileID: fileID) { try emit(call) }
        }
        return url.pathExtension == "jsonl"
            ? try ModelUsageLogParser.readLines(url: url, consume)
            : try JSONArrayObjectStream.read(url: url, key: nil, consume)
    }

    /// One whole run per record: its call count is unknown, so a long-context tier is
    /// bounded rather than chosen. Prompts and responses in a record are never read.
    static func call(from record: [String: Any], fileID: String) -> ModelUsageCall? {
        guard let provider = (record["provider"] as? String)?.lowercased().trimmingCharacters(in: .whitespaces),
              !provider.isEmpty, !provider.contains("/"),
              (record["usageKind"] as? String ?? "run") == "run",
              // Time-bucket aggregates of external scans are not TaskWraith runs.
              record["runCount"] == nil,
              let milliseconds = number(record["timestamp"]), milliseconds > 0 else { return nil }
        let input = number(record["inputTokens"]) ?? 0, output = number(record["outputTokens"]) ?? 0
        let cacheRead = number(record["cacheReadInputTokens"]) ?? 0, cacheWrite = number(record["cacheCreationInputTokens"]) ?? 0
        let total = number(record["totalTokens"]) ?? 0
        let parts = input + output + cacheRead + cacheWrite
        let tokens: ModelTokenCounts
        if total <= 0 || abs(total - parts) < 0.5 {
            tokens = ModelTokenCounts(input: input, cacheRead: cacheRead, cacheWrite: cacheWrite, output: output)
        } else if cacheRead + cacheWrite > 0, cacheRead + cacheWrite <= input, abs(total - (input + output)) < 0.5 {
            // Cache-inclusive input (as Muse reports): the cache fields are subsets of input.
            tokens = ModelTokenCounts(input: input - cacheRead - cacheWrite, cacheRead: cacheRead, cacheWrite: cacheWrite, output: output)
        } else if total > parts {
            // The inclusive total exceeds what was itemised; the excess keeps no category.
            tokens = ModelTokenCounts(input: input, cacheRead: cacheRead, cacheWrite: cacheWrite, output: output, unsplit: total - parts)
        } else {
            tokens = ModelTokenCounts(unsplit: total)
        }
        guard tokens.isValid, tokens.total > 0 else { return nil }
        let model = text(record["model"]) ?? "unknown"
        let rateModel = text(record["costRateModel"])
        let identity = text(record["id"])
            ?? "\(fileID)|\(text(record["runId"]) ?? "")|\(Int(milliseconds))|\(provider)|\(model)"
        return ModelUsageCall(id: ModelUsageLogParser.hash("taskwraith|\(identity)"), source: LocalModelUsageSource.taskwraith.rawValue,
            timestamp: Date(timeIntervalSince1970: milliseconds / 1000), model: String("\(provider)/\(model)".prefix(256)),
            tokens: tokens, rateModel: rateModel.map { String("\(provider)/\($0)".prefix(256)) }, calls: 0,
            inferred: record["tokenCountConfidence"] as? String == "estimated"
                || (projectedProviders.contains(provider) && cacheRead + cacheWrite == 0))
    }

    static func text(_ value: Any?) -> String? {
        guard let value = (value as? String)?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    static func number(_ value: Any?) -> Double? {
        guard let value = (value as? NSNumber)?.doubleValue ?? (value as? String).flatMap(Double.init),
              value.isFinite, value >= 0 else { return nil }
        return value
    }
}

