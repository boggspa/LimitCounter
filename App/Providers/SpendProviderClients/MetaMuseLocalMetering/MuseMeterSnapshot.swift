import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - MuseMeterSnapshot

struct MuseMeterSnapshot: Equatable {
    var museSessionId: String
    var model: String?
    var inputTokens: Double
    var outputTokens: Double
    var cacheReadInputTokens: Double
    var cacheCreationInputTokens: Double
    var reasoningTokens: Double
    var totalTokens: Double
    var durationMs: Double
    var estimatedCostUSD: Double?
    var usageIds: [String]
    var latestRecordedAt: Date?
}

