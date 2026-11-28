import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - MistralSessionCostEstimator

/// Offline TaskWraith doctrine: unique message payload chars÷4 × catalogue rates.
///
/// Live TaskWraith cannot see ACP usage, so it projects `ceil(chars/4)` over the
/// host prompt + assistant/tool stream (not Vibe system/tools config). After the
/// fact, replaying every growing API context turn overcounts (~7× vs TW). Counting
/// each unique `messages.jsonl` payload char once empirically tracks TW's cycle
/// local spend. `session_cost` is ignored — it bills cumulative API prompt tokens
/// at full input price (including cache).
enum MistralSessionCostEstimator {
    struct Estimate {
        let inputTokens: Double
        let outputTokens: Double
        let costUSD: Double
        let source: UsageAnalyticsSource
        let note: String
    }

    private static let jsonlMaximumBytes = 2 * 1_048_576
    static let messagesParseCacheProvider = "mistralVibeMessages"

    /// A `messages.jsonl`'s counts, a pure function of its bytes. `counted`
    /// is false when no line parsed, which sends the estimate to its
    /// fallback just as an unreadable file does.
    private struct CachedCharCounts: Codable {
        let counted: Bool
        let input: Int
        let output: Int

        enum CodingKeys: String, CodingKey {
            case counted = "c"
            case input = "i"
            case output = "o"
        }
    }

    static func estimate(
        activeModel: String?,
        sessionPromptTokens: Double?,
        sessionCompletionTokens: Double?,
        sessionDirectory: URL,
        parseCache: TelemetryParseCache? = nil
    ) -> Estimate {
        let rate = MistralModelRate.lookup(activeModel)
        let jsonlURL = sessionDirectory.appendingPathComponent("messages.jsonl", isDirectory: false)
        if let chars = messageCharCounts(jsonlURL: jsonlURL, parseCache: parseCache) {
            let inputTokens = MistralTokenEstimate.estimateTokensFromChars(chars.input)
            let outputTokens = MistralTokenEstimate.estimateTokensFromChars(chars.output)
            return Estimate(
                inputTokens: Double(inputTokens),
                outputTokens: Double(outputTokens),
                costUSD: rate.estimateUSD(inputTokens: inputTokens, outputTokens: outputTokens),
                source: .localEstimate,
                note: "TaskWraith-style chars÷4 × catalogue"
            )
        }

        // Fallback when messages.jsonl is missing/too large: reprice vendor tokens
        // with the catalogue (never trust opaque session_cost / meta $/M).
        let input = Int(max(sessionPromptTokens ?? 0, 0))
        let output = Int(max(sessionCompletionTokens ?? 0, 0))
        return Estimate(
            inputTokens: Double(input),
            outputTokens: Double(output),
            costUSD: rate.estimateUSD(inputTokens: input, outputTokens: output),
            source: .localEstimate,
            note: "Catalogue × Vibe session tokens"
        )
    }

    /// `uniqueMessageCharCounts`, parsed only when the file has changed since
    /// the last scan. A session's messages stop changing once it ends, and
    /// re-counting a thousand of them was most of a Mistral refresh.
    private static func messageCharCounts(
        jsonlURL: URL,
        parseCache: TelemetryParseCache?
    ) -> (input: Int, output: Int)? {
        let values = try? jsonlURL.resourceValues(
            forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey]
        )
        guard values?.isRegularFile == true,
              let fileSize = values?.fileSize,
              fileSize >= 0,
              fileSize <= jsonlMaximumBytes else { return nil }
        guard let parseCache, let modifiedAt = values?.contentModificationDate else {
            return uniqueMessageCharCounts(jsonlURL: jsonlURL) ?? nil
        }

        if let cached = parseCache.value(
            CachedCharCounts.self,
            provider: messagesParseCacheProvider,
            path: jsonlURL.path,
            modifiedAt: modifiedAt,
            size: fileSize
        ) {
            return cached.counted ? (cached.input, cached.output) : nil
        }
        // An unreadable file is retried next scan rather than cached.
        guard let counts = uniqueMessageCharCounts(jsonlURL: jsonlURL) else { return nil }
        parseCache.store(
            CachedCharCounts(
                counted: counts != nil,
                input: counts?.input ?? 0,
                output: counts?.output ?? 0
            ),
            provider: messagesParseCacheProvider,
            path: jsonlURL.path,
            modifiedAt: modifiedAt,
            size: fileSize
        )
        return counts
    }

    /// UTF-16 code unit counts (JS `.length` / TaskWraith doctrine). Content is never retained.
    /// System prompt / tools_available are excluded — live TW meters host prompt + stream only.
    ///
    /// Nil when the file cannot be read; `.some(nil)` when no line held a
    /// message. The caller has already bounded the file to `jsonlMaximumBytes`.
    private static func uniqueMessageCharCounts(
        jsonlURL: URL
    ) -> (input: Int, output: Int)?? {
        guard let data = try? Data(contentsOf: jsonlURL) else { return nil }

        var inputChars = 0
        var outputChars = 0
        var parsedAnyLine = false
        var lineStart = data.startIndex
        while lineStart < data.endIndex {
            let lineEnd = data[lineStart...].firstIndex(of: 0x0A) ?? data.endIndex
            let line = data[lineStart..<lineEnd]
            lineStart = lineEnd < data.endIndex ? data.index(after: lineEnd) : data.endIndex
            guard !line.isEmpty,
                  let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any],
                  let role = (object["role"] as? String)?.lowercased() else { continue }
            parsedAnyLine = true
            accumulate(role: role, object: object, inputChars: &inputChars, outputChars: &outputChars)
        }

        guard parsedAnyLine || inputChars > 0 || outputChars > 0 else { return .some(nil) }
        return (inputChars, outputChars)
    }

    private static func accumulate(
        role: String,
        object: [String: Any],
        inputChars: inout Int,
        outputChars: inout Int
    ) {
        switch role {
        case "assistant":
            outputChars += utf16Count(object["content"])
            outputChars += utf16Count(object["reasoning_content"])
            outputChars += toolCallChars(object["tool_calls"])
        case "tool":
            inputChars += toolResultChars(object)
        default:
            // user / system / unknown → input lane
            inputChars += utf16Count(object["content"])
        }
    }

    private static func utf16Count(_ value: Any?) -> Int {
        guard let value else { return 0 }
        if let string = value as? String { return string.utf16.count }
        if let number = value as? NSNumber { return "\(number)".utf16.count }
        if JSONSerialization.isValidJSONObject(value),
           let data = try? JSONSerialization.data(withJSONObject: value),
           let text = String(data: data, encoding: .utf8) {
            return text.utf16.count
        }
        return 0
    }

    private static func toolCallChars(_ value: Any?) -> Int {
        guard let calls = value as? [Any] else { return utf16Count(value) }
        var total = 0
        for call in calls {
            guard let object = call as? [String: Any] else {
                total += utf16Count(call)
                continue
            }
            let function = object["function"] as? [String: Any]
            total += utf16Count(function?["name"] ?? object["name"])
            total += utf16Count(function?["arguments"] ?? object["arguments"] ?? object["input"])
        }
        return total
    }

    private static func toolResultChars(_ object: [String: Any]) -> Int {
        let content = utf16Count(object["content"])
        if content > 0 { return content }
        return utf16Count(object["tool_result"] ?? object["output"])
    }
}

