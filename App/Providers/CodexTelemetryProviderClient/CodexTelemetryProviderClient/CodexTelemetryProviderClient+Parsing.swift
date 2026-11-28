import Foundation
import CryptoKit
import SQLite3

/// Reads local Codex telemetry and metadata.
/// This is a no-API, user-controlled source.

// MARK: - CodexTelemetryProviderClient (extension)

extension CodexTelemetryProviderClient {
    func parseRecord(from json: Any, previousCumulative: inout Double?) -> CodexTelemetryRecord? {
        guard let dict = json as? [String: Any],
              let timestamp = firstDate(in: dict, keys: ["timestamp", "time", "created_at", "createdAt", "date"]) else {
            return nil
        }

        let envelopeType = dict["type"] as? String ?? ""
        let payload = dict["payload"] as? [String: Any] ?? [:]
        let payloadType = payload["type"] as? String ?? ""

        // A repeated or empty token_count is not another activity event. Do
        // not fall through to a generic timestamp-based record when it is nil.
        if envelopeType == "event_msg", payloadType == "token_count" {
            return parseSessionTokenCountRecord(
                from: dict,
                timestamp: timestamp,
                previousCumulative: &previousCumulative
            )
        }

        var isPrompt = false
        var isResponse = false
        var isToolEvent = false
        var tokens = 0.0
        let eventName: String

        switch envelopeType {
        case "event_msg":
            eventName = "\(envelopeType).\(payloadType)"
            switch payloadType {
            case "user_message":
                isPrompt = true
            case "agent_message":
                isResponse = true
            case "task_started", "task_complete":
                break
            default:
                return nil
            }

        case "response_item":
            eventName = "\(envelopeType).\(payloadType)"
            switch payloadType {
            case "message":
                switch payload["role"] as? String {
                case "user": isPrompt = true
                case "assistant": isResponse = true
                default: return nil // Developer/system context is not usage.
                }
            case "reasoning", "agent_message":
                isResponse = true
            case "function_call", "function_call_output",
                 "custom_tool_call", "custom_tool_call_output":
                isToolEvent = true
            default:
                return nil
            }

        default:
            // Support structured response logs with explicit usage, while
            // rejecting session metadata, world-state updates, diagnostics and
            // the separate token_usage_record copy of session token counts.
            eventName = ["event", "name", "type", "kind", "metric"]
                .compactMap { dict[$0] as? String }.first ?? ""
            let responseEvents: Set<String> = [
                "response", "response.completed", "completion",
                "codex.response", "codex.completion"
            ]
            guard responseEvents.contains(eventName.lowercased()) else { return nil }
            tokens = tokenEstimate(from: dict, eventName: eventName, target: eventName, body: "")
            guard tokens.isFinite, tokens > 0 else { return nil }
            isResponse = true
        }

        return CodexTelemetryRecord(
            timestamp: timestamp,
            conversationID: firstString(
                in: dict,
                keys: ["conversation_id", "conversationId", "thread_id", "threadId", "session_id", "sessionId", "chat_id", "chatId"]
            ),
            eventName: eventName,
            tokenCount: tokens,
            isPrompt: isPrompt,
            isResponse: isResponse,
            isToolEvent: isToolEvent,
            isApprovalEvent: false,
            eventCount: 1
        )
    }
    /// Codex reports `total_token_usage` as a CUMULATIVE session running total
    /// and `last_token_usage` as that turn's delta. Two things follow.
    ///
    /// Around 16% of token_count events re-emit an unchanged cumulative total,
    /// so taking every `last_token_usage` at face value counts those turns
    /// twice; and a forked session opens carrying its parent's cumulative
    /// baseline, so its first event's total is not its own spend. Tracking the
    /// advance between consecutive events settles both — no advance means a
    /// repeat, while the first event of a fork is still measured by its own
    /// delta. It also removes the need for the old
    /// `?? total_token_usage` fallback, which billed a whole session's running
    /// total as though it were a single turn.
    func parseSessionTokenCountRecord(
        from json: Any,
        timestamp: Date,
        previousCumulative: inout Double?
    ) -> CodexTelemetryRecord? {
        guard let dict = json as? [String: Any],
              let payload = dict["payload"] as? [String: Any],
              let payloadType = payload["type"] as? String,
              payloadType == "token_count" else {
            return nil
        }

        let info = payload["info"] as? [String: Any]
        let cumulative = (info?["total_token_usage"] as? [String: Any]).map(tokenTotal(from:)) ?? 0
        let advance = previousCumulative.map { cumulative - $0 }
        if cumulative > 0 { previousCumulative = cumulative }

        let tokens: Double
        if let usage = info?["last_token_usage"] as? [String: Any] {
            // A repeat restates a turn already counted.
            if let advance, advance <= 0, cumulative > 0 { return nil }
            tokens = tokenTotal(from: usage)
        } else if let advance, advance > 0 {
            // No per-turn breakdown: the advance is this turn's spend.
            tokens = advance
        } else {
            return nil
        }

        guard tokens.isFinite, tokens > 0 else { return nil }

        let conversationID = firstString(
            in: json,
            keys: ["thread_id", "threadId", "conversation_id", "conversationId", "session_id", "sessionId"]
        )

        return CodexTelemetryRecord(
            timestamp: timestamp,
            conversationID: conversationID,
            eventName: payloadType,
            tokenCount: tokens,
            isPrompt: false,
            isResponse: true,
            isToolEvent: false,
            isApprovalEvent: false,
            eventCount: 1
        )
    }
    /// Bounds how many events per 2h bucket reach the persisted snapshot,
    /// without losing the tokens carried by the ones that don't survive.
    ///
    /// The cap exists so a busy hour can't put thousands of events into the
    /// App Group defaults. It used to `continue` past the overflow, which
    /// silently dropped their tokens too — on an hour with hundreds of
    /// token_count events that discarded almost all of the usage it was
    /// supposed to be measuring. Overflow tokens are now folded into the
    /// bucket's last retained event, so the count is bounded while the bucket
    /// total stays exact.
    func cappedHeatmapEvents(from events: [UsageEvent], now: Date) -> [UsageEvent] {
        let cutoff = now.addingTimeInterval(-35 * 24 * 60 * 60)
        var retained: [UsageEvent] = []
        var indexOfLastRetained: [CodexTelemetryBucketKey: Int] = [:]
        var bucketCounts: [CodexTelemetryBucketKey: Int] = [:]
        let calendar = Calendar.current
        // Newest first, so nearly every event shares the previous one's day:
        // its bounds are computed once per day rather than once per event.
        var day: DateInterval?

        for event in events.sorted(by: { $0.timestamp > $1.timestamp }) where event.timestamp >= cutoff && event.timestamp <= now {
            let isSameDay = day.map { $0.start <= event.timestamp && event.timestamp < $0.end } ?? false
            if !isSameDay {
                day = calendar.dateInterval(of: .day, for: event.timestamp)
            }
            let key = CodexTelemetryBucketKey(
                dayStart: day?.start ?? calendar.startOfDay(for: event.timestamp),
                row: calendar.component(.hour, from: event.timestamp) / 2
            )
            guard bucketCounts[key, default: 0] < maxEventsPerHeatmapBucket else {
                // Bucket is full: carry the tokens over rather than dropping them.
                if let tokens = event.tokens, tokens > 0, let index = indexOfLastRetained[key] {
                    let carrier = retained[index]
                    retained[index] = UsageEvent(
                        id: carrier.id,
                        timestamp: carrier.timestamp,
                        tokens: (carrier.tokens ?? 0) + tokens,
                        model: carrier.model,
                        type: carrier.type
                    )
                }
                continue
            }
            bucketCounts[key, default: 0] += 1
            indexOfLastRetained[key] = retained.count
            retained.append(event)
        }

        return retained.sorted { $0.timestamp > $1.timestamp }
    }
    func embeddedJSONObject(from text: String) -> Any? {
        guard let startIndex = text.firstIndex(of: "{"),
              let endIndex = text.lastIndex(of: "}")
        else {
            return nil
        }

        let jsonSubstring = text[startIndex...endIndex]
        guard let data = jsonSubstring.data(using: .utf8) else { return nil }
        return try? JSONSerialization.jsonObject(with: data)
    }
    func tokenEstimate(from json: Any?, eventName: String, target: String, body: String) -> Double {
        let eventText = "\(eventName) \(target) \(body)".lowercased()

        if let json,
           let usage = responseUsageDictionary(in: json, eventText: eventText) {
            return tokenTotal(from: usage)
        }

        guard eventText.contains("response") || eventText.contains("completion") else {
            return 0
        }

        if let total = usageNumber(in: body, key: "total_tokens") {
            return total
        }

        let input = usageNumber(in: body, key: "input_tokens")
            ?? usageNumber(in: body, key: "prompt_tokens")
            ?? usageNumber(in: body, key: "cached_input_tokens")
        let output = usageNumber(in: body, key: "output_tokens")
            ?? usageNumber(in: body, key: "completion_tokens")

        if let input, let output {
            return input + output
        }
        if let input {
            return input
        }
        if let output {
            return output
        }

        return 0
    }
    func responseUsageDictionary(in json: Any, eventText: String) -> [String: Any]? {
        guard let dict = json as? [String: Any] else { return nil }

        if let response = dict["response"] as? [String: Any],
           let usage = response["usage"] as? [String: Any] {
            return usage
        }

        if let usage = dict["usage"] as? [String: Any] {
            return usage
        }

        for key in ["data", "result", "payload", "item", "message"] {
            if let nested = dict[key] as? [String: Any],
               let usage = responseUsageDictionary(in: nested, eventText: eventText) {
                return usage
            }
        }

        if eventText.contains("response") || eventText.contains("completion") {
            for value in dict.values {
                if let nested = value as? [String: Any],
                   let usage = responseUsageDictionary(in: nested, eventText: eventText) {
                    return usage
                }
            }
        }

        return nil
    }
    func tokenTotal(from usage: [String: Any]) -> Double {
        if let total = exactNumber(in: usage, key: "total_tokens"), total > 0 {
            return total
        }

        if let total = exactNumber(in: usage, key: "totalTokens"), total > 0 {
            return total
        }

        let input = exactNumber(in: usage, key: "input_tokens")
            ?? exactNumber(in: usage, key: "prompt_tokens")
            ?? exactNumber(in: usage, key: "cached_input_tokens")
        let output = exactNumber(in: usage, key: "output_tokens")
            ?? exactNumber(in: usage, key: "completion_tokens")

        if let input, let output {
            return input + output
        }
        if let input {
            return input
        }
        if let output {
            return output
        }

        return 0
    }
    func exactNumber(in dict: [String: Any], key: String) -> Double? {
        if let value = dict[key] as? Double {
            return value
        }
        if let value = dict[key] as? Int {
            return Double(value)
        }
        if let value = dict[key] as? NSNumber {
            return value.doubleValue
        }
        if let value = dict[key] as? String, let parsed = Double(value) {
            return parsed
        }
        return nil
    }
    func usageNumber(in body: String, key: String) -> Double? {
        let pattern = #""usage"\s*:\s*\{[^}]*""# + NSRegularExpression.escapedPattern(for: key) + #""\s*:\s*([0-9]+(?:\.[0-9]+)?)"#
        guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
            return nil
        }

        let range = NSRange(body.startIndex..., in: body)
        guard let match = regex.firstMatch(in: body, options: [], range: range),
              match.numberOfRanges > 1,
              let captureRange = Range(match.range(at: 1), in: body),
              let value = Double(body[captureRange]) else {
            return nil
        }

        return value
    }
    func extractEventName(from json: Any?, target: String, body: String) -> String {
        if let json,
           let eventName = firstString(in: json, keys: ["event", "name", "type", "kind", "metric"]) {
            return eventName
        }

        if !target.isEmpty {
            return target
        }

        if let delimiterIndex = body.firstIndex(of: ":") {
            let prefix = body[body.startIndex..<delimiterIndex]
            return prefix.trimmingCharacters(in: .whitespaces)
        }

        return "codex.log"
    }
    func classifyPrompt(target: String, body: String) -> Bool {
        classifyPrompt(lowercasedText: "\(target) \(body)".lowercased())
    }
    func classifyResponse(target: String, body: String) -> Bool {
        classifyResponse(lowercasedText: "\(target) \(body)".lowercased())
    }
    func classifyToolEvent(target: String, body: String) -> Bool {
        classifyToolEvent(lowercasedText: "\(target) \(body)".lowercased())
    }
    func classifyApprovalEvent(target: String, body: String) -> Bool {
        classifyApprovalEvent(lowercasedText: "\(target) \(body)".lowercased())
    }
    func classifyPrompt(lowercasedText text: String) -> Bool {
        text.contains("submission_dispatch")
            || text.contains("user_input")
            || text.contains("prompt")
            || text.contains("run_sampling_request")
    }
    func classifyResponse(lowercasedText text: String) -> Bool {
        text.contains("response.completed")
            || text.contains("response.created")
            || text.contains("response.in_progress")
            || text.contains("responses_websocket")
    }
    func classifyToolEvent(lowercasedText text: String) -> Bool {
        text.contains("tool")
            || text.contains("exec_command")
            || text.contains("list_tools")
            || text.contains("function")
    }
    func classifyApprovalEvent(lowercasedText text: String) -> Bool {
        text.contains("approval")
            || text.contains("exec_policy")
            || text.contains("policy")
            || text.contains("permission")
    }
    func stringValue(forColumn index: Int32, statement: OpaquePointer?) -> String? {
        guard let statement, let textPointer = sqlite3_column_text(statement, index) else {
            return nil
        }
        return String(cString: textPointer)
    }
    func firstNumber(in text: String, keys: [String]) -> Double? {
        for key in keys {
            let pattern = #"\#(key)\s*[:=]\s*([0-9]+(?:\.[0-9]+)?)"#
            guard let regex = try? NSRegularExpression(pattern: pattern, options: [.caseInsensitive]) else {
                continue
            }

            let range = NSRange(text.startIndex..., in: text)
            guard let match = regex.firstMatch(in: text, options: [], range: range),
                  match.numberOfRanges > 1,
                  let captureRange = Range(match.range(at: 1), in: text),
                  let value = Double(text[captureRange])
            else {
                continue
            }

            return value
        }

        return nil
    }
    func firstString(in json: Any, keys: [String]) -> String? {
        guard let dict = json as? [String: Any] else { return nil }

        for key in keys {
            if let value = dict[key] as? String {
                let trimmed = value.trimmingCharacters(in: .whitespacesAndNewlines)
                if !trimmed.isEmpty { return trimmed }
            }
        }

        for value in dict.values {
            if let nested = firstString(in: value, keys: keys) {
                return nested
            }
        }

        return nil
    }
    func firstDate(in json: Any, keys: [String]) -> Date? {
        guard let raw = firstString(in: json, keys: keys) else {
            return nil
        }

        if let date = Self.iso8601WithFractionalSeconds.date(from: raw) {
            return date
        }

        let fallback = ISO8601DateFormatter()
        fallback.formatOptions = [.withInternetDateTime]
        if let date = fallback.date(from: raw) {
            return date
        }

        if let epoch = Double(raw) {
            return Date(timeIntervalSince1970: epoch)
        }

        return nil
    }
    static func stableEventID(for record: CodexTelemetryRecord) -> UUID {
        let timestamp = String(format: "%.9f", record.timestamp.timeIntervalSince1970)
        let key = [
            timestamp,
            record.conversationID ?? "",
            record.eventName,
            String(format: "%.3f", record.tokenCount),
            record.isPrompt ? "prompt" : "",
            record.isResponse ? "response" : "",
            record.isToolEvent ? "tool" : "",
            record.isApprovalEvent ? "approval" : ""
        ].joined(separator: "|")

        let digest = SHA256.hash(data: Data(key.utf8))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50
        bytes[8] = (bytes[8] & 0x3F) | 0x80

        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
    static let iso8601WithFractionalSeconds: ISO8601DateFormatter = {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter
    }()
}
