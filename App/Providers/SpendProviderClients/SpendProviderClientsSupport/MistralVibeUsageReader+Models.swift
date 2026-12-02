import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - MistralVibeUsageReader

extension MistralVibeUsageReader {

    struct SessionMeta: Decodable {
        struct Stats: Decodable {
            let sessionPromptTokens: Double?
            let sessionCompletionTokens: Double?
            let sessionCost: Double?
            let inputPricePerMillion: Double?
            let outputPricePerMillion: Double?

            enum CodingKeys: String, CodingKey {
                case sessionPromptTokens = "session_prompt_tokens"
                case sessionCompletionTokens = "session_completion_tokens"
                case sessionCost = "session_cost"
                case inputPricePerMillion = "input_price_per_million"
                case outputPricePerMillion = "output_price_per_million"
            }
        }

        struct Configuration: Decodable {
            let activeModel: String?

            enum CodingKeys: String, CodingKey {
                case activeModel = "active_model"
            }
        }

        let startTime: String?
        let endTime: String?
        let stats: Stats?
        let config: Configuration?

        enum CodingKeys: String, CodingKey {
            case startTime = "start_time"
            case endTime = "end_time"
            case stats
            case config
        }
    }
    struct DailyKey: Hashable {
        let start: Date
        let model: String
    }
    struct DailyValue {
        var inputTokens = 0.0
        var outputTokens = 0.0
        var costUSD = 0.0
        var requests = 0.0
        var note = "TaskWraith-style chars÷4 × catalogue"
    }
    /// What a scan uses from one `meta.json`. The files run to a few hundred
    /// KB each, so decoding a thousand of them on every refresh cost more
    /// than the rest of the scan; this is cached until the file changes.
    struct CachedSessionMeta: Codable {
        /// False when the file did not decode or carried no stats, which
        /// skips the session.
        let usable: Bool
        let timestamp: Date?
        let startedAt: Date?
        let activeModel: String?
        let sessionPromptTokens: Double?
        let sessionCompletionTokens: Double?

        enum CodingKeys: String, CodingKey {
            case usable = "u"
            case timestamp = "t"
            case startedAt = "s"
            case activeModel = "m"
            case sessionPromptTokens = "p"
            case sessionCompletionTokens = "c"
        }

        init(data: Data) {
            guard let meta = try? JSONDecoder().decode(SessionMeta.self, from: data),
                  let stats = meta.stats else {
                self.init(
                    usable: false,
                    timestamp: nil,
                    activeModel: nil,
                    sessionPromptTokens: nil,
                    sessionCompletionTokens: nil
                )
                return
            }
            self.init(
                usable: true,
                timestamp: ProviderDateParser.parse(meta.endTime) ?? ProviderDateParser.parse(meta.startTime),
                startedAt: ProviderDateParser.parse(meta.startTime),
                activeModel: meta.config?.activeModel?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
                sessionPromptTokens: stats.sessionPromptTokens,
                sessionCompletionTokens: stats.sessionCompletionTokens
            )
        }

        init(
            usable: Bool,
            timestamp: Date?,
            startedAt: Date? = nil,
            activeModel: String?,
            sessionPromptTokens: Double?,
            sessionCompletionTokens: Double?
        ) {
            self.usable = usable
            self.timestamp = timestamp
            self.startedAt = startedAt
            self.activeModel = activeModel
            self.sessionPromptTokens = sessionPromptTokens
            self.sessionCompletionTokens = sessionCompletionTokens
        }
    }
}
