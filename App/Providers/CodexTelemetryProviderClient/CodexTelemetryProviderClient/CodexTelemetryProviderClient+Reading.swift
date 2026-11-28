import Foundation
import CryptoKit
import SQLite3

/// Reads local Codex telemetry and metadata.
/// This is a no-API, user-controlled source.

// MARK: - CodexTelemetryProviderClient (extension)

extension CodexTelemetryProviderClient {
    /// Cache-aware wrapper around `readTelemetryRecords`. Only session JSONL is
    /// cached: `logs_2.sqlite` and the rolling text logs change on virtually
    /// every refresh, so caching those would only churn the store.
    func cachedTelemetryRecords(for info: CodexTelemetryFileInfo) -> CodexParsedTelemetryFile {
        guard isSessionTelemetryURL(info.url) else {
            return CodexParsedTelemetryFile(records: (try? readTelemetryRecords(from: info.url)) ?? [])
        }

        if let cached = parseCache.value(
            CodexParsedTelemetryFile.self,
            provider: Self.parseCacheProvider,
            path: info.url.path,
            modifiedAt: info.modificationDate,
            size: info.fileSize
        ) {
            return cached
        }

        let parsed = CodexParsedTelemetryFile(records: (try? readTelemetryRecords(from: info.url)) ?? [])
        parseCache.store(
            parsed,
            provider: Self.parseCacheProvider,
            path: info.url.path,
            modifiedAt: info.modificationDate,
            size: info.fileSize
        )
        return parsed
    }
    func readTelemetryRecords(from url: URL) throws -> [CodexTelemetryRecord] {
        if url.lastPathComponent == "logs_2.sqlite" {
            // This database is a diagnostic log, not a record of model usage.
            // Configuration reloads, polling and other idle messages must not
            // become synthetic heatmap events. Use session records instead.
            return []
        }

        let data = try telemetryTextData(from: url)
        guard let text = String(data: data, encoding: .utf8) else {
            return []
        }

        var records: [CodexTelemetryRecord] = []
        // Per-file running total, so token_count events can be reduced to
        // per-turn deltas. Nil until the first one is seen.
        var previousCumulative: Double?
        for line in text.split(whereSeparator: \.isNewline) {
            guard let lineData = line.data(using: .utf8) else { continue }
            guard let json = try? JSONSerialization.jsonObject(with: lineData) else { continue }
            if let record = parseRecord(from: json, previousCumulative: &previousCumulative) {
                records.append(record)
            }
        }

        return records
    }
    func telemetryTextData(from url: URL) throws -> Data {
        let maxBytes = isSessionTelemetryURL(url) ? maxSessionTelemetryBytes : maxTextTelemetryBytes
        let size = fileSize(for: url)
        guard size > maxBytes else {
            return try Data(contentsOf: url)
        }

        return try tailData(from: url, maxBytes: maxBytes)
    }
    func tailData(from url: URL, maxBytes: Int) throws -> Data {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }

        let endOffset = try handle.seekToEnd()
        let startOffset = endOffset > UInt64(maxBytes) ? endOffset - UInt64(maxBytes) : 0
        try handle.seek(toOffset: startOffset)
        guard var data = try handle.readToEnd() else {
            return Data()
        }

        if startOffset > 0,
           let firstNewline = data.firstIndex(of: 0x0A),
           firstNewline < data.index(before: data.endIndex) {
            let nextLine = data.index(after: firstNewline)
            data = Data(data[nextLine..<data.endIndex])
        }

        return data
    }
}
