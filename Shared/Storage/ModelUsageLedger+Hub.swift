import Foundation
import SQLite3

/// Checkpoints, transcript matches and calls advance together. If a file is
/// replaced or a transcript arrives late, replay from the first affected part
/// in file order so one transcript can still absorb only one Hub request.
nonisolated extension ModelUsageLedger {
    func hubInvalidations() throws -> [String: Double] {
        let query = try prepare("SELECT substr(key,10),value FROM meta WHERE key GLOB 'hubDirty:*'")
        defer { sqlite3_finalize(query) }
        var result: [String: Double] = [:]
        var status = sqlite3_step(query)
        while status == SQLITE_ROW {
            result[String(cString: sqlite3_column_text(query, 0))] = sqlite3_column_double(query, 1)
            status = sqlite3_step(query)
        }
        guard status == SQLITE_DONE else { throw error() }
        return result
    }

    /// Parts are numbered in input order. A failed read or cancellation must
    /// leave the previous cursor, all its matches and the last good totals intact.
    func importHub(replacingFrom first: Int?, matchWindow: TimeInterval,
                   read: (_ emit: (ModelUsageCall, String?, Int) throws -> Void) throws -> String) throws {
        try execute("BEGIN IMMEDIATE")
        do {
            try execute("""
                CREATE TABLE IF NOT EXISTS hubMatches (
                    source TEXT, file TEXT, call TEXT, part INTEGER,
                    PRIMARY KEY(source,file,call)) WITHOUT ROWID;
                CREATE INDEX IF NOT EXISTS transcript_time ON calls(source,at) WHERE source NOT GLOB 'hub:*';
                """)
            var earliest = try first.flatMap { try removeHubTail(from: $0) }
            let match = try prepare("""
                INSERT INTO hubMatches
                SELECT source,file,call,?6 FROM calls c
                WHERE source NOT GLOB 'hub:*' AND source=?1 AND at BETWEEN ?2-?3 AND ?2+?3
                  AND ABS(output-?4)<=MAX(1,?4*0.01) AND ABS(total-?5)<=MAX(16,?5*0.01)
                  AND NOT EXISTS (SELECT 1 FROM hubMatches m
                                  WHERE m.source=c.source AND m.file=c.file AND m.call=c.call)
                ORDER BY ABS(at-?2),c.rowid LIMIT 1
                """)
            defer { sqlite3_finalize(match) }
            let insert = try prepareCallInsert()
            defer { sqlite3_finalize(insert) }
            let previous = try prepare("SELECT MIN(at) FROM calls WHERE source=? AND call=?")
            defer { sqlite3_finalize(previous) }
            let cursor = try read { call, transcript, part in
                let at = call.timestamp.timeIntervalSince1970
                if let transcript {
                    sqlite3_reset(match)
                    bind(transcript, 1, match)
                    sqlite3_bind_double(match, 2, at)
                    sqlite3_bind_double(match, 3, matchWindow)
                    sqlite3_bind_double(match, 4, call.tokens.output)
                    sqlite3_bind_double(match, 5, call.tokens.total)
                    sqlite3_bind_int64(match, 6, Int64(part))
                    try step(match)
                    if sqlite3_changes(database) > 0 { return }
                }
                sqlite3_reset(previous)
                bind(call.source, 1, previous); bind(call.id, 2, previous)
                guard sqlite3_step(previous) == SQLITE_ROW else { throw error() }
                if sqlite3_column_type(previous, 0) != SQLITE_NULL {
                    earliest = min(earliest ?? at, sqlite3_column_double(previous, 0))
                }
                sqlite3_reset(previous)
                earliest = min(earliest ?? at, at)
                try insertCall(call, source: call.source, file: String(part), using: insert)
            }
            if let earliest {
                try noteChanged(at: earliest)
                try setMetaValue(String(try generation() + 1), for: "generation")
            }
            try setMetaValue(cursor, for: "hubCursor")
            try execute("DELETE FROM meta WHERE key GLOB 'hubDirty:*'")
            try Task.checkCancellation()
            try execute("COMMIT")
        } catch {
            try? execute("ROLLBACK")
            throw error
        }
    }

    private func removeHubTail(from first: Int) throws -> Double? {
        let suffix = first == 0 ? "" : " AND CAST(file AS INTEGER)>=\(first)"
        let query = try prepare("""
            SELECT MIN(at) FROM calls WHERE (source,call) IN
                (SELECT source,call FROM calls WHERE source GLOB 'hub:*'\(suffix))
            """)
        defer { sqlite3_finalize(query) }
        guard sqlite3_step(query) == SQLITE_ROW else { throw error() }
        let earliest = sqlite3_column_type(query, 0) == SQLITE_NULL ? nil : sqlite3_column_double(query, 0)
        sqlite3_reset(query)
        try execute("DELETE FROM calls WHERE source GLOB 'hub:*'\(suffix)")
        try execute("DELETE FROM hubMatches WHERE part>=\(first)")
        if first == 0 { try execute("DELETE FROM files WHERE source GLOB 'hub:*'") }
        return earliest
    }
}
