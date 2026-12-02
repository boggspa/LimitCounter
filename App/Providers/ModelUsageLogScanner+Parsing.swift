import Foundation
import CryptoKit

/// Owns the local ledger off the main actor. Only callers holding an existing folder
/// grant may supply roots; this type never discovers home folders or reads credentials.
extension ModelUsageLogScanner {

    static func parse(_ url: URL, source: LocalModelUsageSource, fileID: String,
                              emit: (ModelUsageCall) throws -> Void) throws -> Int {
        switch source {
        case .codex, .claude: return try ModelUsageLogParser.read(url: url, source: source, fileID: fileID, emit: emit)
        case .taskwraith:
            switch TaskWraithUsageParser.transcriptProvider(url) {
            case "codex"?:
                return try ModelUsageLogParser.read(url: url, source: .codex, fileID: fileID) { try emit(TaskWraithUsageParser.transcript($0, provider: "codex")) }
            case "kimi"?:
                return try KimiWireParser.read(url: url, fileID: fileID) { try emit(TaskWraithUsageParser.transcript($0, provider: "kimi")) }
            default: return try TaskWraithUsageParser.read(url: url, fileID: fileID, emit: emit)
            }
        case .grok: return try GrokUsageParser.read(url: url, fileID: fileID, emit: emit)
        case .gemini: return try GeminiChatParser.read(url: url, fileID: fileID, emit: emit)
        case .kimi: return try KimiWireParser.read(url: url, fileID: fileID, emit: emit)
        case .antigravity: return try AntigravityTranscriptParser.read(url: url, emit: emit)
        case .mistral:
            return try MistralVibeSessionParser.read(url: url, fileID: fileID, emit: emit)
        }
    }
    static func monthKey(_ date: Date) -> String {
        let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month], from: date)
        return String(format: "%04d-%02d", parts.year ?? 1970, parts.month ?? 1)
    }
    /// Identifies the saved archive these buckets came from, so a replaced or
    /// missing file is never mistaken for the current rollup.
    static func stamp(_ archive: ModelUsageArchive) -> String {
        "\(archive.version):\(archive.generatedAt.timeIntervalSince1970):\(archive.buckets.count)"
    }
    static func dated(_ coverage: [ModelUsageCoverage], buckets: [ModelUsageRollup]) -> [ModelUsageCoverage] {
        var bounds: [String: (first: Date, last: Date)] = [:]
        for row in buckets {
            let known = bounds[row.source]
            bounds[row.source] = (min(known?.first ?? row.start, row.start), max(known?.last ?? row.start, row.start))
        }
        return coverage.map { value in
            var copy = value
            copy.firstEvent = bounds[value.source]?.first; copy.lastEvent = bounds[value.source]?.last
            return copy
        }
    }
    static let rollupStateKey = "rollupState"
    /// Reads Provider Hub's usage ledger into the ledger, dropping the requests a
    /// transcript already records so no call is counted twice.
    func indexProviderHub(_ folder: URL, accounts: [ProviderHubAccount],
                                  ledger: ModelUsageLedger, now: Date) throws {
        let files = ProviderHubUsageReader.ledgerFiles(in: folder)
        try ledger.clearSources(withPrefix: ProviderHubUsageReader.sourcePrefix)
        guard !files.isEmpty else { return }
        var rows: [ProviderHubUsageRow] = []
        for file in files {
            rows.append(contentsOf: ProviderHubUsageReader.rows(in: file))
        }
        rows = rows.filter { $0.tokens.total > 0 && $0.timestamp <= now }
        guard !rows.isEmpty else { return }
        let earliest = rows.map(\.timestamp).min() ?? now
        let latest = rows.map(\.timestamp).max() ?? now
        let existing = try ledger.callsNear(from: earliest.addingTimeInterval(-ProviderHubUsageReader.matchWindow),
                                            to: latest.addingTimeInterval(ProviderHubUsageReader.matchWindow),
                                            excludingPrefix: ProviderHubUsageReader.sourcePrefix)
        let unique = ProviderHubUsageReader.uniqueRows(rows, existing: existing)
        // One ledger entry per source and month, so a re-read replaces exactly what it wrote.
        var grouped: [String: [ProviderHubUsageRow]] = [:]
        for row in unique {
            let source = ProviderHubUsageReader.source(for: row, accounts: accounts)
            grouped[source, default: []].append(row)
        }
        for (source, sourceRows) in grouped {
            var byFile: [String: [ProviderHubUsageRow]] = [:]
            for row in sourceRows {
                let month = Self.monthKey(row.timestamp)
                byFile[month, default: []].append(row)
            }
            for (month, monthRows) in byFile {
                var modified = now
                var bytes = 0
                if let file = files.first(where: { $0.lastPathComponent.hasPrefix(month) }),
                   let values = try? file.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey]) {
                    modified = values.contentModificationDate ?? now
                    bytes = values.fileSize ?? 0
                }
                try ledger.replaceFile(source: source, file: month, modified: modified, bytes: bytes, version: 1) { emit in
                    for row in monthRows { try emit(ProviderHubUsageReader.call(for: row, source: source)) }
                    return 0
                }
            }
        }
    }
}
