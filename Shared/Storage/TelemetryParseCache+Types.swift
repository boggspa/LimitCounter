import Foundation

/// Per-file cache of parsed telemetry, so a refresh only pays to parse files
/// that actually changed.
///
/// Provider scans re-read the same session logs on every refresh. Those files
/// are append-only and mostly cold, so parsing them repeatedly is the dominant
/// cost of a scan and the reason byte/file caps had to be set low enough to
/// hurt accuracy. Keying on `(provider, path, modifiedAt, size)` makes a
/// repeat scan near-free and lets those caps be set for correctness instead.
///
/// - Each provider stores its own `Codable` record type, so one cache serves
///   all of them. A payload is decoded at most once per process and the
///   decoded value stays in memory, so an unchanged file costs a dictionary
///   lookup on every later refresh rather than a JSON decode.
/// - On disk the cache is JSONL: a header line, then one
///   `identity<TAB>payload` line per file. `persist()` appends lines for the
///   files that changed, plus tombstones for evicted ones, and rewrites the
///   file only once superseded lines outweigh live ones. Rewriting the whole
///   store on every refresh cost more than the parsing it saved.
/// - All disk IO is best-effort. A missing or corrupt cache simply means a
///   full re-parse, never a wrong or missing usage surface.
///
/// **Bump `formatVersion` whenever a provider's parse output changes shape or
/// semantics.** Entries are keyed on file identity alone, so an unchanged file
/// would otherwise keep serving the previous parser's records indefinitely.

// MARK: - TelemetryParseCache (extension)

extension TelemetryParseCache {
    struct Key: Hashable {
        let provider: String
        let path: String
    }
    struct FileHeader: Codable {
        let version: Int
        let layout: Int?
    }
    /// The part of a line before the tab. A tombstone has no tab and no
    /// identity: it records that the file's entry was evicted.
    struct LineIdentity: Codable {
        let provider: String
        let path: String
        let modifiedAt: Double?
        let size: Int?

        enum CodingKeys: String, CodingKey {
            case provider = "p"
            case path = "f"
            case modifiedAt = "m"
            case size = "s"
        }
    }
    /// One line of the whole-file layout that preceded layout 2.
    struct LegacyEntry: Decodable {
        let provider: String
        let path: String
        let modifiedAt: Double
        let size: Int
        let payload: Data

        enum CodingKeys: String, CodingKey {
            case provider = "p"
            case path = "f"
            case modifiedAt = "m"
            case size = "s"
            case payload = "d"
        }
    }
    struct Entry {
        let modifiedAt: Double
        let size: Int
        /// The encoded identity, kept so neither an append nor a rewrite
        /// re-encodes anything.
        let identity: Data
        /// The records as JSON, exactly as written after the tab.
        let payload: Data
        /// The decoded records, filled on first lookup.
        var decoded: Any?

        var lineByteCount: Int { identity.count + payload.count + 2 }

        func matches(modifiedAt: Date, size: Int) -> Bool {
            self.size == size && abs(self.modifiedAt - modifiedAt.timeIntervalSince1970) < 0.000_001
        }
    }
}
