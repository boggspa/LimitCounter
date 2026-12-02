import Foundation
import SQLite3


/// Used serially by ModelUsageLogScanner. One row per file/call permits a changed or
/// truncated file to replace its own contribution atomically. Global ranking collapses
/// copied transcripts while retaining the most complete response, not the first chunk.

// MARK: - ModelUsageArchiveStore

/// The compact, path-free archive is shared with the app and CloudKit. The request ledger
/// stays on the collecting Mac and is never copied into defaults or cloud status records.
nonisolated enum ModelUsageArchiveStore {
    static var directory: URL {
        let manager = FileManager.default
        let root = manager.containerURL(forSecurityApplicationGroupIdentifier: "group.com.chrisizatt.LLMUsageCounter")
            ?? manager.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0].appendingPathComponent("LimitCounter")
        return root.appendingPathComponent("ModelUsage", isDirectory: true)
    }

    /// Schema 2 lives beside the schema 1 file, which an older build can still read.
    static func load(from directory: URL = directory) -> ModelUsageArchive {
        for name in ["rollups-v2.json", "rollups-v1.json"] {
            if let data = try? Data(contentsOf: directory.appendingPathComponent(name)),
               let archive = try? ModelUsageArchive.decode(data) { return archive }
        }
        return .empty
    }

    static func save(_ archive: ModelUsageArchive, to directory: URL = directory) throws {
        _ = try archive.validated()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        try encoder.encode(archive).write(to: directory.appendingPathComponent("rollups-v2.json"), options: .atomic)
        try writeHeatmap(archive, to: directory)
    }

    static func writeHeatmap(_ archive: ModelUsageArchive, to directory: URL) throws {
        let history = archive.heatmapHistory(now: archive.generatedAt)
        try JSONEncoder().encode(history).write(to: directory.appendingPathComponent(ActivityHeatmapHistory.filename), options: .atomic)
    }
}

