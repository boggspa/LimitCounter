import Foundation
import CryptoKit
import SQLite3

/// Reads local Codex telemetry and metadata.
/// This is a no-API, user-controlled source.
// MARK: - CodexTelemetryFileInfo

struct CodexTelemetryFileInfo {
    let url: URL
    let modificationDate: Date
    let fileSize: Int
}

struct CodexTelemetryRecord: Codable {
    let timestamp: Date
    let conversationID: String?
    let eventName: String
    let tokenCount: Double
    let isPrompt: Bool
    let isResponse: Bool
    let isToolEvent: Bool
    let isApprovalEvent: Bool
    let eventCount: Double

    // Short keys: these are cached per file and a busy day runs to hundreds of
    // thousands of records.
    enum CodingKeys: String, CodingKey {
        case timestamp = "t"
        case conversationID = "c"
        case eventName = "e"
        case tokenCount = "k"
        case isPrompt = "p"
        case isResponse = "r"
        case isToolEvent = "o"
        case isApprovalEvent = "a"
        case eventCount = "n"
    }
}

/// One file's records with their heatmap event IDs. An ID hashes a formatted
/// key, so deriving them once per parsed file rather than per record on every
/// refresh is what lets an unchanged session cost nothing. Encoded as the bare
/// record array, the parse cache's existing format.
struct CodexParsedTelemetryFile: Codable {
    let records: [CodexTelemetryRecord]
    let eventIDs: [UUID]

    init(records: [CodexTelemetryRecord]) {
        self.records = records
        eventIDs = records.map(CodexTelemetryProviderClient.stableEventID(for:))
    }

    init(from decoder: Decoder) throws {
        self.init(records: try [CodexTelemetryRecord](from: decoder))
    }

    func encode(to encoder: Encoder) throws {
        try records.encode(to: encoder)
    }
}

struct CodexTelemetryBucketKey: Hashable {
    let dayStart: Date
    let row: Int
}
