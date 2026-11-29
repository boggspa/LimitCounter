import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif

// MARK: - TaskWraith Unified Telemetry Source

/// Reads TaskWraith's unified usage telemetry (`usage.json`) and emits
/// per-provider `UsageEvent` records.
///
/// TaskWraith maintains a JSON array at
/// `~/Library/Application Support/taskwraith/usage.json` that records every
/// chat/run across providers — Kimi, Gemini, Codex, Claude — in a clean
/// structured form. This is a richer signal than per-provider local
/// scanners for users who drive activity through TaskWraith, since one
/// file aggregates everything.
extension AGBenchUsageReader {

    static let usageFileRelativePath = "usage.json"
    static let maximumUsageFileBytes = 32 * 1_024 * 1_024
    /// A `usage.json` record with a provider and a timestamp; records without
    /// either are never events for any provider.
    struct Row {
        let provider: String
        let timestamp: Date
        let totalTokens: Double?
        let model: String?
    }
    /// The last parsed version of `usage.json`. TaskWraith rewrites the file
    /// only when a run finishes, yet Claude, Codex and Kimi each re-parsed
    /// all of it on every refresh.
    static let parsedRowsLock = NSLock()
    static var parsedRows: (path: String, modifiedAt: Date, size: Int, rows: [Row])?

    /// The file's rows, parsed only when it has changed since the last call.
    static func parsedRows(of fileURL: URL, modifiedAt: Date?, size: Int) -> ParsedRows {
        parsedRowsLock.lock()
        let memo = parsedRows
        parsedRowsLock.unlock()
        if let memo, let modifiedAt,
           memo.path == fileURL.path, memo.modifiedAt == modifiedAt, memo.size == size {
            return .rows(memo.rows)
        }

        guard let data = try? Data(contentsOf: fileURL, options: .mappedIfSafe) else { return .unreadable }
        guard let records = try? JSONSerialization.jsonObject(with: data) as? [[String: Any]] else {
            return .unexpectedShape
        }
        var rows: [Row] = []
        rows.reserveCapacity(records.count)
        for record in records {
            guard let provider = (record["provider"] as? String)?.lowercased(),
                  // Timestamps are Unix epoch milliseconds.
                  let timestampMs = JSONValueParsing.numericValue(record["timestamp"]) else { continue }
            rows.append(
                Row(
                    provider: provider,
                    timestamp: Date(timeIntervalSince1970: timestampMs / 1000),
                    totalTokens: JSONValueParsing.numericValue(record["totalTokens"]),
                    model: record["model"] as? String
                )
            )
        }

        if let modifiedAt {
            parsedRowsLock.lock()
            parsedRows = (fileURL.path, modifiedAt, size, rows)
            parsedRowsLock.unlock()
        }
        return .rows(rows)
    }
    enum ParsedRows {
        case unreadable
        case unexpectedShape
        case rows([Row])
    }
}
