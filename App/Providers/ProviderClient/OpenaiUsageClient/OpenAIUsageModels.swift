import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - OpenAIErrorEnvelope

struct OpenAIErrorEnvelope: Decodable {
    let error: OpenAIErrorDetail
}


// MARK: - OpenAIErrorDetail

struct OpenAIErrorDetail: Decodable {
    let message: String
}


// MARK: - OpenAIUsageBucketPage

struct OpenAIUsageBucketPage: Decodable {
    let object: String
    let data: [OpenAIUsageBucket]
    let hasMore: Bool
    let nextPage: String?

    private enum CodingKeys: String, CodingKey {
        case object
        case data
        case hasMore = "has_more"
        case nextPage = "next_page"
    }
}


// MARK: - OpenAIUsageBucket

struct OpenAIUsageBucket: Decodable {
    let object: String
    let startTime: TimeInterval
    let endTime: TimeInterval
    let results: [OpenAICompletionsUsageResult]

    private enum CodingKeys: String, CodingKey {
        case object
        case startTime = "start_time"
        case endTime = "end_time"
        case results
    }
}


// MARK: - OpenAICompletionsUsageResult

struct OpenAICompletionsUsageResult: Decodable {
    let inputTokens: Double
    let outputTokens: Double
    let inputCachedTokens: Double?
    let inputAudioTokens: Double?
    let outputAudioTokens: Double?
    let numModelRequests: Double
    let model: String?
    let projectID: String?

    var totalTokens: Double {
        inputTokens + outputTokens + (inputAudioTokens ?? 0) + (outputAudioTokens ?? 0)
    }

    private enum CodingKeys: String, CodingKey {
        case inputTokens = "input_tokens"
        case outputTokens = "output_tokens"
        case inputCachedTokens = "input_cached_tokens"
        case inputAudioTokens = "input_audio_tokens"
        case outputAudioTokens = "output_audio_tokens"
        case numModelRequests = "num_model_requests"
        case model
        case projectID = "project_id"
    }
}


// MARK: - OpenAIRateLimitListResponse

struct OpenAIRateLimitListResponse: Decodable {
    let object: String
    let data: [OpenAIRateLimit]
    let firstID: String?
    let lastID: String?
    let hasMore: Bool

    private enum CodingKeys: String, CodingKey {
        case object
        case data
        case firstID = "first_id"
        case lastID = "last_id"
        case hasMore = "has_more"
    }
}


// MARK: - OpenAIRateLimit

struct OpenAIRateLimit: Decodable {
    let id: String
    let model: String
    let maxRequestsPer1Minute: Double
    let maxTokensPer1Minute: Double
    let maxRequestsPer1Day: Double?
    let maxImagesPer1Minute: Double?
    let maxAudioMegabytesPer1Minute: Double?
    let batch1DayMaxInputTokens: Double?

    private enum CodingKeys: String, CodingKey {
        case id
        case model
        case maxRequestsPer1Minute = "max_requests_per_1_minute"
        case maxTokensPer1Minute = "max_tokens_per_1_minute"
        case maxRequestsPer1Day = "max_requests_per_1_day"
        case maxImagesPer1Minute = "max_images_per_1_minute"
        case maxAudioMegabytesPer1Minute = "max_audio_megabytes_per_1_minute"
        case batch1DayMaxInputTokens = "batch_1_day_max_input_tokens"
    }
}


// MARK: - OpenAIUsageTotals

struct OpenAIUsageTotals {
    var requests: Double
    var tokens: Double

    static let zero = OpenAIUsageTotals(requests: 0, tokens: 0)
}


// MARK: - OpenAIAnalyticsTotals

struct OpenAIAnalyticsTotals {
    var tokens: Double = 0
    var requests: Double = 0
    var cost: Double = 0
}


// MARK: - OpenAICostBucketPage

struct OpenAICostBucketPage: Decodable {
    let object: String?
    let data: [OpenAICostBucket]
    let hasMore: Bool
    let nextPage: String?

    private enum CodingKeys: String, CodingKey {
        case object
        case data
        case hasMore = "has_more"
        case nextPage = "next_page"
    }
}


// MARK: - OpenAICostBucket

struct OpenAICostBucket: Decodable {
    let object: String?
    let startTime: TimeInterval
    let endTime: TimeInterval
    let results: [OpenAICostResult]

    private enum CodingKeys: String, CodingKey {
        case object
        case startTime = "start_time"
        case endTime = "end_time"
        case results
    }
}

