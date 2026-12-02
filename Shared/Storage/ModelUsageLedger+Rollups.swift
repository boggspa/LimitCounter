import Foundation
import SQLite3


/// Used serially by ModelUsageLogScanner. One row per file/call permits a changed or
/// truncated file to replace its own contribution atomically. Global ranking collapses
/// copied transcripts while retaining the most complete response, not the first chunk.
nonisolated extension ModelUsageLedger {

    func rollups(now: Date) throws -> [ModelUsageRollup] { try rollupPass(now: now).buckets }
    /// Buckets of the winning copy of every call first seen from `from` on (every call when
    /// nil), and the earliest transcript call per coverage key. A pass from a day continues
    /// an earlier one: `earlier` holds that pass's watermarks, of which those before `from`
    /// still stand, and only calls with a copy on or after `from` are read.
    func rollupPass(now: Date, from: Date? = nil, earlier: [String: Date] = [:]) throws
        -> (buckets: [ModelUsageRollup], watermarks: [String: Date]) {
        // Every copy of each call seen from `from` on, looked up by identity.
        let calls = from == nil ? "calls WHERE at >= ?1 AND at <= ?2" : """
            (SELECT DISTINCT source AS s,call AS k FROM calls WHERE at >= ?3 AND at <= ?2)
                JOIN calls ON source=s AND call=k WHERE at >= ?1 AND at <= ?2
            """
        let statement = try prepare("""
            SELECT payload,first_at FROM (
                SELECT payload,MIN(at) OVER(PARTITION BY source,call) AS first_at,
                       ROW_NUMBER() OVER(PARTITION BY source,call ORDER BY output DESC,total DESC,at DESC,file) AS rank
                FROM \(calls)
            ) WHERE rank=1\(from == nil ? "" : " AND first_at >= ?3")
            """)
        defer { sqlite3_finalize(statement) }
        sqlite3_bind_double(statement, 1, ModelUsageAggregation.retentionStart(now).timeIntervalSince1970)
        sqlite3_bind_double(statement, 2, now.timeIntervalSince1970)
        if let from { sqlite3_bind_double(statement, 3, from.timeIntervalSince1970) }
        var result: [String: ModelUsageRollup] = [:]
        var rates: [String: ModelRate?] = [:]
        // Run records wait until every transcript call has lowered its coverage watermark.
        var watermarks = from.map { from in earlier.filter { $0.value < from } } ?? [:]
        var runs: [(key: String, call: ModelUsageCall)] = []
        var status = sqlite3_step(statement)
        while status == SQLITE_ROW {
            if let bytes = sqlite3_column_blob(statement, 0) {
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
                var call = try decoder.decode(ModelUsageCall.self, from: data)
                call.timestamp = Date(timeIntervalSince1970: sqlite3_column_double(statement, 1))
                if let key = ModelUsageAggregation.coverageKey(of: call) {
                    watermarks[key] = min(watermarks[key] ?? call.timestamp, call.timestamp)
                }
                if let key = ModelUsageAggregation.coverageKey(ofRun: call) { runs.append((key, call)) }
                else { ModelUsageAggregation.add(call, now: now, into: &result, rates: &rates) }
            }
            status = sqlite3_step(statement)
        }
        guard status == SQLITE_DONE else { throw error() }
        for run in runs where watermarks[run.key].map({ run.call.timestamp < $0 }) ?? true {
            ModelUsageAggregation.add(run.call, now: now, into: &result, rates: &rates)
        }
        return (result.values.sorted { $0.id < $1.id }, watermarks)
    }
    /// Saves a finished rollup's state and watermarks and clears the changes it absorbed,
    /// in one transaction, so a later rollup never continues from a mismatched pair.
    func commitRollup(state: String, for key: String, watermarks: [String: Date]) throws {
        let marks = String(decoding: try encoder.encode(watermarks.mapValues(\.timeIntervalSince1970)), as: UTF8.self)
        try execute("BEGIN IMMEDIATE")
        do {
            try setMetaValue(state, for: key)
            try setMetaValue(marks, for: Self.watermarksKey)
            let clear = try prepare("DELETE FROM meta WHERE key=?")
            defer { sqlite3_finalize(clear) }
            bind(Self.changedKey, 1, clear); try step(clear)
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }
    /// The watermarks the last committed rollup ended with.
    func watermarks() throws -> [String: Date]? {
        guard let text = try metaValue(Self.watermarksKey),
              let values = try? decoder.decode([String: Double].self, from: Data(text.utf8)) else { return nil }
        return values.mapValues { Date(timeIntervalSince1970: $0) }
    }
}
