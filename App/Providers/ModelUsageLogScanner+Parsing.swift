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

    private nonisolated struct HubPart: Codable {
        let file: Int
        let offset: Int
        var through: [String: Double] = [:]
        var future: Date?
    }

    private nonisolated struct HubCursor: Codable {
        let identity: Data
        var files: [HubFile] = []
        var parts: [HubPart] = []
    }

    private nonisolated struct HubFile: Codable {
        let identity: String
        let modified: Date
        let bytes: Int
        var digest = Data()
        var terminated = false

        init(_ url: URL) throws {
            let values = try url.resourceValues(forKeys: [.contentModificationDateKey, .fileSizeKey, .isRegularFileKey])
            guard let size = values.fileSize, let date = values.contentModificationDate, values.isRegularFile == true else {
                throw ModelUsageError.incompleteFile
            }
            identity = ModelUsageLogParser.hash(url.standardizedFileURL.path)
            modified = date
            bytes = size
        }

        mutating func fingerprint(_ url: URL, previous: HubFile?) throws -> Bool {
            let handle = try FileHandle(forReadingFrom: url)
            defer { try? handle.close() }
            var hash = SHA256()
            var offset = 0
            var matches = false
            let prefix = previous?.bytes ?? 0
            while offset < bytes {
                try Task.checkCancellation()
                let boundary = offset < prefix ? min(bytes, prefix) : bytes
                guard let chunk = try ModelUsageLogParser.nextChunk(handle, limit: boundary - offset), !chunk.isEmpty else {
                    throw ModelUsageError.incompleteFile
                }
                hash.update(data: chunk)
                offset += chunk.count
                if offset == prefix { matches = Data(hash.finalize()) == previous?.digest }
                terminated = chunk.last == 10
            }
            digest = Data(hash.finalize())
            return matches
        }
    }

    func indexProviderHub(_ folder: URL, accounts: [ProviderHubAccount], ledger: ModelUsageLedger, now: Date) throws {
        let urls = try ProviderHubUsageReader.ledgerFiles(in: folder)
        let mapping = accounts.map { [$0.key.rawValue, $0.label, $0.folderSHA256] }
        let identity = Data(SHA256.hash(data: try ledger.encoder.encode(mapping)))
        let saved = try ledger.metaValue("hubCursor").flatMap { try? ledger.decoder.decode(HubCursor.self, from: Data($0.utf8)) }
        let previous = saved.flatMap { $0.identity == identity ? $0 : nil }
        var cursor = previous ?? HubCursor(identity: identity)
        let old = cursor.files
        cursor.files = try urls.map(HubFile.init)
        var file = min(urls.count, old.count)
        var offset = 0
        for index in urls.indices {
            let prior = index < old.count ? old[index] : nil
            let current = cursor.files[index]
            if let prior, prior.identity == current.identity, prior.bytes == current.bytes, prior.modified == current.modified {
                cursor.files[index] = prior
                continue
            }
            let matches = try cursor.files[index].fingerprint(urls[index], previous: prior)
            if index < file {
                file = index
                if let prior, prior.identity == current.identity, matches, prior.terminated, current.bytes > prior.bytes {
                    offset = prior.bytes
                }
            }
        }

        let dirty = try ledger.hubInvalidations()
        let first = cursor.parts.firstIndex { part in
            if part.file > file || (part.file == file && part.offset >= offset) { return true }
            if let future = part.future, future <= now { return true }
            return part.through.contains { source, last in (dirty[source] ?? .infinity) <= last }
        }
        if let first {
            let part = cursor.parts[first]
            if part.file < file || (part.file == file && part.offset < offset) {
                file = part.file
                offset = part.offset
            }
            cursor.parts.removeSubrange(first...)
        }
        if previous != nil, file == urls.count, old.count == urls.count, first == nil {
            if !dirty.isEmpty { try ledger.execute("DELETE FROM meta WHERE key GLOB 'hubDirty:*'") }
            return
        }

        let window = ProviderHubUsageReader.matchWindow
        try ledger.importHub(replacingFrom: previous == nil ? 0 : first, matchWindow: window) { emit in
            for index in file..<urls.count {
                let start = index == file ? offset : 0
                let end = cursor.files[index].bytes
                if start == 0 || cursor.parts.last?.file != index {
                    cursor.parts.append(HubPart(file: index, offset: start))
                }
                var part = cursor.parts.count - 1
                try ProviderHubUsageReader.readRows(in: urls[index], offset: start, end: end) { row, position in
                    guard row.tokens.isValid, row.tokens.total > 0 else { return }
                    if position - cursor.parts[part].offset >= 512 * 1024 {
                        part += 1
                        cursor.parts.append(HubPart(file: index, offset: position))
                    }
                    if row.timestamp > now {
                        let previous = cursor.parts[part].future ?? row.timestamp
                        cursor.parts[part].future = min(previous, row.timestamp)
                        return
                    }
                    let transcript = ProviderHubUsageReader.transcriptSource(for: row.provider)
                    if let transcript {
                        let last = cursor.parts[part].through[transcript] ?? -.infinity
                        cursor.parts[part].through[transcript] = max(last, row.timestamp.timeIntervalSince1970 + window)
                    }
                    let source = ProviderHubUsageReader.source(for: row, accounts: accounts)
                    try emit(ProviderHubUsageReader.call(for: row, source: source), transcript, part)
                }
                let after = try HubFile(URL(fileURLWithPath: urls[index].path))
                guard after.bytes >= end, after.bytes > end || after.modified == cursor.files[index].modified else {
                    throw ModelUsageError.incompleteFile
                }
            }
            return String(decoding: try ledger.encoder.encode(cursor), as: UTF8.self)
        }
    }
}
