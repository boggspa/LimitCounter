import Foundation

/// Reads local Gemini CLI history and metadata from the user's machine.
/// This is a no-API, user-controlled source that turns session files into
/// normalized usage snapshots.
///
/// Request Quotas (based on Gemini CLI documentation):
/// - OAuth Personal (Google account): 1,000 requests/day
/// - API Key (free tier): 250 requests/day (Flash model only)
/// - Vertex AI Express: varies by account
// MARK: - CLI Quota Fetching

struct GeminiCLIQuota {
    let dailyLimit: Double
    let remainingRequests: Double
    let resetDate: Date?
}

enum GeminiCLIExecutor {
    /// Runs `echo "/stats model" | gemini` and parses the output
    static func fetchRealTimeQuota() async -> GeminiCLIQuota? {
        #if os(macOS)
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/usr/bin/env")
        task.arguments = ["bash", "-c", "echo \"/stats model\" | gemini --raw-output --accept-raw-output-risk"]

        let outputPipe = Pipe()
        task.standardOutput = outputPipe
        task.standardError = Pipe() // Silence errors

        do {
            try task.run()
            task.waitUntilExit()

            let data = outputPipe.fileHandleForReading.readDataToEndOfFile()
            guard let output = String(data: data, encoding: .utf8) else { return nil }

            return parseCLIStats(output)
        } catch {
            print("[GeminiProvider] CLI execution failed: \(error)")
            return nil
        }
        #else
        return nil
        #endif
    }

    private static func parseCLIStats(_ output: String) -> GeminiCLIQuota? {
        var dailyLimit: Double?
        var remaining: Double?
        var resetDate: Date?

        let lines = output.components(separatedBy: .newlines)
        for line in lines {
            let trimmed = line.trimmingCharacters(in: .whitespaces)

            if trimmed.contains("Daily Limit:"),
               let value = extractDouble(from: trimmed) {
                dailyLimit = value
            } else if trimmed.contains("Remaining:"),
                      let value = extractDouble(from: trimmed) {
                remaining = value
            } else if trimmed.contains("Reset after:") {
                resetDate = parseResetDate(from: trimmed)
            }
        }

        guard let dailyLimit, let remaining else { return nil }
        return GeminiCLIQuota(dailyLimit: dailyLimit, remainingRequests: remaining, resetDate: resetDate)
    }

    private static func extractDouble(from text: String) -> Double? {
        let pattern = "([\\d,]+)"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []),
              let match = regex.firstMatch(in: text, options: [], range: NSRange(text.startIndex..., in: text)) else {
            return nil
        }
        let valueStr = (text as NSString).substring(with: match.range(at: 1)).replacingOccurrences(of: ",", with: "")
        return Double(valueStr)
    }

    private static func parseResetDate(from text: String) -> Date? {
        // reuse existing parseQuotaReset logic or similar
        let pattern = "(\\d+)h\\s*(\\d+)m\\s*(\\d+)s"
        guard let regex = try? NSRegularExpression(pattern: pattern, options: []),
              let match = regex.firstMatch(in: text, options: [], range: NSRange(text.startIndex..., in: text)) else {
            return nil
        }

        let hours = Int((text as NSString).substring(with: match.range(at: 1))) ?? 0
        let minutes = Int((text as NSString).substring(with: match.range(at: 2))) ?? 0
        let seconds = Int((text as NSString).substring(with: match.range(at: 3))) ?? 0

        let totalSeconds = hours * 3600 + minutes * 60 + seconds
        return Date().addingTimeInterval(TimeInterval(totalSeconds))
    }
}

struct GeminiMetadata {
    var activeEmail: String?
    var authType: String?
    var defaultModel: String?
}

struct GeminiSessionFile: Decodable {
    let sessionId: String
    let messages: [GeminiMessage]
}

/// First line of a `.jsonl` session file. The CLI writes a small metadata
/// record before any messages — we only need the sessionId to satisfy
/// `GeminiSessionFile`'s shape; the rest is for the Gemini CLI's own use.
struct GeminiSessionMetadata: Decodable {
    let sessionId: String
}

struct GeminiMessage: Decodable {
    let id: String?
    let timestamp: Date?
    let type: String
    let tokens: GeminiTokens?
    let model: String?
    let content: String?

    // Custom init to handle polymorphic content (String or array of text objects)
    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)

        id = try container.decodeIfPresent(String.self, forKey: .id)
        timestamp = try container.decodeIfPresent(Date.self, forKey: .timestamp)
        type = try container.decode(String.self, forKey: .type)
        tokens = try container.decodeIfPresent(GeminiTokens.self, forKey: .tokens)
        model = try container.decodeIfPresent(String.self, forKey: .model)

        // Content can be String or Array of text objects
        if let stringContent = try? container.decode(String.self, forKey: .content) {
            content = stringContent
        } else if let arrayContent = try? container.decode([GeminiContentItem].self, forKey: .content) {
            content = arrayContent.compactMap { $0.text }.joined(separator: "\n")
        } else {
            content = nil
        }
    }

    private enum CodingKeys: String, CodingKey {
        case id, timestamp, type, tokens, model, content
    }
}

private struct GeminiContentItem: Decodable {
    let text: String?
}

struct GeminiTokens: Decodable {
    let input: Double
    let output: Double
    let cached: Double?
    let thoughts: Double?
    let total: Double
}

