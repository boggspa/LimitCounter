import Foundation
import SQLite3


/// Used serially by ModelUsageLogScanner. One row per file/call permits a changed or
/// truncated file to replace its own contribution atomically. Global ranking collapses
/// copied transcripts while retaining the most complete response, not the first chunk.
nonisolated extension ModelUsageLedger {

    /// Notes the earliest instant a replaced file's changed calls reach, counting every copy
    /// of each changed call in any file, before and after, since those copies decide its
    /// winner and first time. The mark accumulates until a rollup absorbs it.
    func markChanged(source: String, file: String) throws {
        let statement = try prepare("""
            WITH changed(call) AS (
                SELECT call FROM temp.previous p WHERE NOT EXISTS (
                    SELECT 1 FROM calls c WHERE c.source=?1 AND c.file=?2 AND c.call=p.call
                        AND c.at=p.at AND c.output=p.output AND c.total=p.total AND c.payload=p.payload)
                UNION
                SELECT call FROM calls c WHERE c.source=?1 AND c.file=?2 AND NOT EXISTS (
                    SELECT 1 FROM temp.previous p WHERE p.call=c.call
                        AND p.at=c.at AND p.output=c.output AND p.total=c.total AND p.payload=c.payload))
            SELECT MIN(at) FROM (
                SELECT at FROM calls WHERE source=?1 AND call IN (SELECT call FROM changed)
                UNION ALL SELECT at FROM temp.previous WHERE call IN (SELECT call FROM changed))
            """)
        defer { sqlite3_finalize(statement) }
        bind(source, 1, statement); bind(file, 2, statement)
        guard sqlite3_step(statement) == SQLITE_ROW else { throw error() }
        guard sqlite3_column_type(statement, 0) != SQLITE_NULL else { return }
        let instant = sqlite3_column_double(statement, 0)
        let key = "hubDirty:" + source
        if instant < (try metaValue(key).flatMap(Double.init) ?? .infinity) {
            try setMetaValue(String(instant), for: key)
        }
        try noteChanged(at: instant)
    }

    func noteChanged(at instant: Double) throws {
        // Whole seconds a second early: the text is exact and never later than the call.
        let earliest = Int64(floor(instant)) - 1
        if let known = try metaValue(Self.changedKey).flatMap(Int64.init), known <= earliest { return }
        try setMetaValue(String(earliest), for: Self.changedKey)
    }
    func error() -> ModelUsageError { .database(String(cString: sqlite3_errmsg(database))) }
    func execute(_ sql: String) throws {
        guard sqlite3_exec(database, sql, nil, nil, nil) == SQLITE_OK else { throw error() }
    }
    func prepare(_ sql: String) throws -> OpaquePointer? {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(database, sql, -1, &statement, nil) == SQLITE_OK else { throw error() }
        return statement
    }
    func bind(_ value: String, _ index: Int32, _ statement: OpaquePointer?) {
        sqlite3_bind_text(statement, index, value, -1, transient)
    }
    func step(_ statement: OpaquePointer?) throws {
        guard sqlite3_step(statement) == SQLITE_DONE else { throw error() }
    }
}
