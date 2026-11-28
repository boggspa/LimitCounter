import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - ClaudeUsageRecord

struct ClaudeUsageRecord: Codable {
    let timestamp: Date
    let tokens: Double
    /// requestId+messageId of the API call this row came from, used to dedupe
    /// the same call across transcripts. Nil when the row carried neither id.
    let callIdentity: String?

    init(timestamp: Date, tokens: Double, callIdentity: String? = nil) {
        self.timestamp = timestamp
        self.tokens = tokens
        self.callIdentity = callIdentity
    }

    enum CodingKeys: String, CodingKey {
        case timestamp = "t"
        case tokens = "k"
        case callIdentity = "c"
    }
}

