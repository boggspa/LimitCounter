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
}
