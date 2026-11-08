import Foundation
import CryptoKit

/// Owns the local ledger off the main actor. Only callers holding an existing folder
/// grant may supply roots; this type never discovers home folders or reads credentials.
actor ModelUsageLogScanner {
    static let shared = ModelUsageLogScanner()
    /// Bump a source's version when its parser changes; its files are then re-read.
    /// Bump a source's version when its parser's output changes, so cached files re-parse.
    static func parserVersion(_ source: LocalModelUsageSource) -> Int { source == .taskwraith ? 2 : 1 }
    private let directory: URL
    /// Ledger rollup passes, whole or from a changed day; unchanged refreshes must not add to it.
    private(set) var rollupPasses = 0
    /// The UTC day the last pass rebuilt from; nil when it rebuilt everything.
    private(set) var rebuiltFrom: Date?

    init(directory: URL = ModelUsageArchiveStore.directory) { self.directory = directory }

    func scan(roots: [LocalModelUsageSource: URL], now: Date = Date(),
              progress: @Sendable (String) async -> Void = { _ in }) async throws -> ModelUsageArchive {
        try await scan(accountRoots: roots.mapValues { [$0] }, now: now, progress: progress)
    }

    /// `accountRoots` holds one folder per account of a source. Every copy of a request
    /// still resolves to one winner, so accounts sharing a folder or a log count once.
    func scan(accountRoots: [LocalModelUsageSource: [URL]], hubFolder: URL? = nil,
              hubAccounts: [ProviderHubAccount] = [], now: Date = Date(),
              progress: @Sendable (String) async -> Void = { _ in }) async throws -> ModelUsageArchive {
        let ledger = try ModelUsageLedger(url: directory.appendingPathComponent("requests-v1.sqlite"))
        let previousArchive = ModelUsageArchiveStore.load(from: directory)
        var coverage = previousArchive.coverage
        // Each status change redraws the dashboard, so only files being parsed are reported,
        // at most every two seconds; an unchanged refresh reports nothing.
        var reported = Date.distantPast
        for source in LocalModelUsageSource.allCases {
            guard let roots = accountRoots[source], !roots.isEmpty else { continue }
            var failed = 0
            var seenFiles = Set<String>()
            var files = roots.flatMap { Self.logFiles(for: source, root: $0, failed: &failed) }
                .filter { seenFiles.insert($0.0.standardizedFileURL.path).inserted }
            files.sort { $0.1 > $1.1 }
            for (index, file) in files.enumerated() {
                try Task.checkCancellation()
                let key = ModelUsageLogParser.hash(file.0.standardizedFileURL.path)
                let version = Self.parserVersion(source)
                if try ledger.isCurrent(source: source.rawValue, file: key, modified: file.1, bytes: file.2, version: version) { continue }
                if Date().timeIntervalSince(reported) >= 2 {
                    reported = Date()
                    await progress("\(source.title) · \(index + 1) of \(files.count) logs")
                }
                do {
                    try ledger.replaceFile(source: source.rawValue, file: key, modified: file.1, bytes: file.2, version: version) { emit in
                        let malformed = try Self.parse(file.0, source: source, fileID: key, emit: emit)
                        let after = try file.0.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey])
                        // A growing log is safely retried; do not cache a partial version as complete.
                        guard after.fileSize == file.2, after.contentModificationDate == file.1 else { throw ModelUsageError.incompleteFile }
                        return malformed
                    }
                } catch is CancellationError { throw CancellationError() }
                catch { failed += 1 }
            }
            coverage.removeAll { $0.source == source.rawValue }
            coverage.append(ModelUsageCoverage(source: source.rawValue, scannedAt: now, files: files.count,
                unreadableFiles: failed, malformedLines: try ledger.malformedLines(source: source.rawValue),
                status: files.isEmpty ? "No readable logs in the connected folder" : (failed > 0 ? "Partial scan; cached history retained" : "Local logs indexed")))
        }
        // Provider Hub's permanent usage ledger joins the same ledger, so its requests
        // are counted once, under the account Hub served them with.
        if let hubFolder {
            try indexProviderHub(hubFolder, accounts: hubAccounts, ledger: ledger, now: now)
        }
        // Rollups change only with the ledger, a parser, the rate catalog or the
        // aggregation rules, or when the clock reaches the next UTC midnight (resolution
        // and retention step daily) or a future-dated call. Otherwise reuse the saved
        // buckets; CloudKit publication is retried by the caller either way. The saved
        // state is the rules, ledger generation, valid-until time and archive stamp.
        let rules = [String(ModelUsageArchive.schemaVersion), String(ModelUsageAggregation.version),
                     ModelRateCatalog.revision, LocalModelUsageSource.allCases.map { "\($0.rawValue)=\(Self.parserVersion($0))" }.joined(separator: ",")]
            .joined(separator: "|")
        let generation = String(try ledger.generation())
        let saved = try ledger.metaValue(Self.rollupStateKey).flatMap { text -> [String]? in
            let state = text.split(separator: "\n", omittingEmptySubsequences: false).map(String.init)
            guard state.count == 4, state[0] == rules, let validUntil = Double(state[2]), now.timeIntervalSince1970 < validUntil,
                  state[3] == Self.stamp(previousArchive) else { return nil }
            return state
        }
        if let saved, saved[1] == generation {
            var archive = previousArchive
            archive.coverage = Self.dated(coverage, buckets: archive.buckets)
            if archive.hasSameContent(as: previousArchive) { return previousArchive }
            archive.generatedAt = now
            try ModelUsageArchiveStore.save(archive, to: directory)
            try ledger.setMetaValue([rules, generation, saved[2], Self.stamp(archive)].joined(separator: "\n"), for: Self.rollupStateKey)
            return archive
        }
        // While the saved buckets hold for these rules and this day, a changed ledger is
        // rebuilt only from the UTC day of its earliest changed call: buckets never cross
        // midnight, and no earlier call's winner, first time or watermark can have moved.
        var kept: [ModelUsageRollup] = []
        var from: Date?
        var earlier: [String: Date] = [:]
        if saved != nil, let marks = try ledger.watermarks() {
            let day = try ledger.changedFrom().map(ModelUsageAggregation.dayStart) ?? .distantFuture
            if day > ModelUsageAggregation.retentionStart(now) {
                kept = previousArchive.buckets.filter { $0.start < day }
                from = day
                earlier = marks
            }
        }
        var pass = (buckets: [ModelUsageRollup](), watermarks: earlier)
        // A file can change without any of its calls changing; then nothing is rebuilt.
        if from != .distantFuture {
            rollupPasses += 1
            rebuiltFrom = from
            if from == nil { try ledger.prune(now: now) }
            pass = try ledger.rollupPass(now: now, from: from, earlier: earlier)
        }
        var archive = ModelUsageArchive(generatedAt: now, buckets: (kept + pass.buckets).sorted { $0.id < $1.id })
        archive.coverage = Self.dated(coverage, buckets: archive.buckets)
        let validUntil = try ledger.nextRollupChange(after: now).timeIntervalSince1970
        if archive.hasSameContent(as: previousArchive) { archive = previousArchive }
        else { try ModelUsageArchiveStore.save(archive, to: directory) }
        try ledger.commitRollup(state: [rules, generation, String(validUntil), Self.stamp(archive)].joined(separator: "\n"),
                                for: Self.rollupStateKey, watermarks: pass.watermarks)
        return archive
    }

    private static let rollupStateKey = "rollupState"

    private static func parse(_ url: URL, source: LocalModelUsageSource, fileID: String,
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
        case .mistral: return try MistralVibeSessionParser.read(url: url, fileID: fileID, emit: emit)
        }
    }


    /// Reads Provider Hub's usage ledger into the ledger, dropping the requests a
    /// transcript already records so no call is counted twice.
    private func indexProviderHub(_ folder: URL, accounts: [ProviderHubAccount],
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

    private static func monthKey(_ date: Date) -> String {
        let parts = Calendar(identifier: .gregorian).dateComponents([.year, .month], from: date)
        return String(format: "%04d-%02d", parts.year ?? 1970, parts.month ?? 1)
    }

    /// Where each source keeps its logs beneath the folder (or file) the user granted.
    static func logFiles(for source: LocalModelUsageSource, root: URL, failed: inout Int) -> [(URL, Date, Int)] {
        let keys: Set<URLResourceKey> = [.isRegularFileKey, .isSymbolicLinkKey, .contentModificationDateKey, .fileSizeKey]
        func entry(_ url: URL) -> (URL, Date, Int)? {
            guard let info = try? url.resourceValues(forKeys: keys), info.isRegularFile == true, info.isSymbolicLink != true,
                  let modified = info.contentModificationDate, let size = info.fileSize else { return nil }
            return (url, modified, size)
        }
        let isFile = (try? root.resourceValues(forKeys: [.isDirectoryKey]))?.isDirectory == false
        let folders: [URL]
        let accepts: (URL) -> Bool
        var files: [(URL, Date, Int)] = []
        switch source {
        case .codex:
            folders = [root.appendingPathComponent("sessions"), root.appendingPathComponent("archived_sessions")]
            accepts = { $0.pathExtension == "jsonl" }
        case .claude:
            folders = [root.lastPathComponent == "projects" ? root : root.appendingPathComponent("projects")]
            accepts = { $0.pathExtension == "jsonl" }
        case .taskwraith:
            // The grant may be TaskWraith's data folder or its `usage.json` alone.
            let names = TaskWraithUsageParser.files
            if isFile { return names.contains(root.lastPathComponent) ? [entry(root)].compactMap { $0 } : [] }
            files = names.compactMap { entry(root.appendingPathComponent($0)) }
            let codex = root.appendingPathComponent("codex-home")
            folders = [codex.appendingPathComponent("sessions"), codex.appendingPathComponent("archived_sessions"),
                       root.appendingPathComponent("kimi-acp-seats-v2")]
            accepts = { TaskWraithUsageParser.transcriptProvider($0) == "codex" ? $0.pathExtension == "jsonl" : $0.lastPathComponent == "wire.jsonl" }
        case .grok:
            // Provider setup may have granted `~/.grok`, its `bin`/`downloads`, or the binary.
            var folder = isFile ? root.deletingLastPathComponent() : root
            if ["bin", "downloads"].contains(folder.lastPathComponent) { folder.deleteLastPathComponent() }
            folders = [folder.appendingPathComponent("sessions")]
            accepts = { $0.lastPathComponent == "usage.json" }
        case .gemini:
            // Chats sit in `tmp/<project>/chats/`, subagent chats one folder deeper.
            folders = [(isFile ? root.deletingLastPathComponent() : root).appendingPathComponent("tmp")]
            accepts = { ["json", "jsonl"].contains($0.pathExtension) && $0.deletingLastPathComponent().pathComponents.suffix(2).contains("chats") }
        case .kimi:
            // The Kimi grant may be the config folder, its `credentials`, or `kimi-code.json`.
            var folder = root
            if isFile { folder = folder.deletingLastPathComponent() }
            if folder.lastPathComponent == "credentials" { folder.deleteLastPathComponent() }
            folders = [folder.appendingPathComponent("sessions")]
            accepts = { $0.lastPathComponent == "wire.jsonl" }
        case .mistral:
            // The Vibe grant may be `~/.vibe`, its `logs` or `logs/session`, or one `meta.json`.
            var folder = isFile ? root.deletingLastPathComponent().deletingLastPathComponent() : root
            if folder.lastPathComponent == "logs" { folder.appendPathComponent("session") }
            else if folder.lastPathComponent != "session" { folder.appendPathComponent("logs/session") }
            folders = [folder]
            accepts = { $0.lastPathComponent == "meta.json" }
        }
        var unreadable = 0
        defer { failed += unreadable }
        for folder in folders {
            guard FileManager.default.fileExists(atPath: folder.path) else { continue }
            guard let enumerator = FileManager.default.enumerator(at: folder, includingPropertiesForKeys: Array(keys),
                options: [.skipsHiddenFiles], errorHandler: { _, _ in unreadable += 1; return true }) else { unreadable += 1; continue }
            while let url = enumerator.nextObject() as? URL {
                guard accepts(url), let file = entry(url) else { continue }
                files.append(file)
            }
        }
        return files
    }

    /// Identifies the saved archive these buckets came from, so a replaced or
    /// missing file is never mistaken for the current rollup.
    private static func stamp(_ archive: ModelUsageArchive) -> String {
        "\(archive.version):\(archive.generatedAt.timeIntervalSince1970):\(archive.buckets.count)"
    }

    private static func dated(_ coverage: [ModelUsageCoverage], buckets: [ModelUsageRollup]) -> [ModelUsageCoverage] {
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
}

/// Streaming parser: bounded lines and no tail/file-count truncation. Per-call records
/// survive only as token counts, model, time and hashed identity in the local ledger.
nonisolated enum ModelUsageLogParser {
    static func hash(_ value: String) -> String { SHA256.hash(data: Data(value.utf8)).map { String(format: "%02x", $0) }.joined() }

    static func read(url: URL, source: LocalModelUsageSource, fileID: String,
                     emit: (ModelUsageCall) throws -> Void) throws -> Int {
        var parser = State(source: source, fileID: fileID)
        return try readLines(url: url) { json in
            if let call = parser.consume(json) { try emit(call) }
        }
    }

    /// Reads one chunk inside its own pool: a long synchronous scan never drains the
    /// caller's pool, so autoreleased chunks would otherwise hold whole files resident.
    static func nextChunk(_ handle: FileHandle) throws -> Data? {
        try autoreleasepool { try handle.read(upToCount: 512 * 1024) }
    }

    /// Streams JSON Lines objects; blank lines are skipped and anything else that is
    /// not an object is counted as malformed without stopping the file.
    static func readLines(url: URL, _ handleObject: ([String: Any]) throws -> Void) throws -> Int {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        var buffer = Data(), malformed = 0, skipping = false
        func consume(_ line: Data) throws {
            guard !line.allSatisfy({ $0 == 32 || $0 == 9 || $0 == 13 }) else { return }
            try autoreleasepool {
                guard let json = try? JSONSerialization.jsonObject(with: line) as? [String: Any] else { malformed += 1; return }
                try handleObject(json)
            }
        }
        while let chunk = try nextChunk(handle), !chunk.isEmpty {
            try Task.checkCancellation()
            buffer.append(chunk)
            var start = buffer.startIndex
            while let newline = buffer[start...].firstIndex(of: 10) {
                if !skipping { try consume(Data(buffer[start..<newline])) }
                skipping = false
                start = buffer.index(after: newline)
            }
            buffer.removeSubrange(buffer.startIndex..<start)
            if buffer.count > 16 * 1024 * 1024 { buffer.removeAll(keepingCapacity: false); skipping = true; malformed += 1 }
        }
        if !skipping { try consume(buffer) }
        return malformed
    }

    nonisolated struct State {
        let source: LocalModelUsageSource
        let fileID: String
        var model = "Unknown model"
        var session = ""
        var previous: [String: Double]?
        var sequence = 0
        private let fractional: ISO8601DateFormatter = {
            let value = ISO8601DateFormatter(); value.formatOptions = [.withInternetDateTime, .withFractionalSeconds]; return value
        }()
        private let plain = ISO8601DateFormatter()

        init(source: LocalModelUsageSource, fileID: String) { self.source = source; self.fileID = fileID }

        mutating func consume(_ row: [String: Any]) -> ModelUsageCall? {
            let payload = row["payload"] as? [String: Any] ?? [:]
            if source == .codex {
                if row["type"] as? String == "session_meta" { session = payload["id"] as? String ?? session }
                if row["type"] as? String == "turn_context" { model = cleanModel(payload["model"]) }
            }
            guard let stamp = row["timestamp"] as? String,
                  let timestamp = fractional.date(from: stamp) ?? plain.date(from: stamp) else { return nil }
            if source == .claude {
                guard let message = row["message"] as? [String: Any], let usage = message["usage"] as? [String: Any] else { return nil }
                let counts = ModelTokenCounts(input: number(usage, "input_tokens"), cacheRead: number(usage, "cache_read_input_tokens"),
                    cacheWrite: number(usage, "cache_creation_input_tokens"), output: number(usage, "output_tokens"),
                    reasoning: number(usage["output_tokens_details"] as? [String: Any] ?? [:], "thinking_tokens"))
                guard counts.total > 0 else { return nil }
                let request = row["requestId"] as? String ?? ""
                let messageID = message["id"] as? String ?? ""
                let identity = request.isEmpty && messageID.isEmpty
                    ? "\(fileID)|\(row["uuid"] as? String ?? stamp)" : "\(request)|\(messageID)"
                return ModelUsageCall(id: hash(identity), source: source.rawValue, timestamp: timestamp, model: cleanModel(message["model"]), tokens: counts)
            }
            guard payload["type"] as? String == "token_count", let info = payload["info"] as? [String: Any],
                  let total = info["total_token_usage"] as? [String: Any] else { return nil }
            let keys = ["input_tokens", "cached_input_tokens", "cache_write_input_tokens", "output_tokens", "reasoning_output_tokens", "total_tokens"]
            let current = Dictionary(uniqueKeysWithValues: keys.map { ($0, number(total, $0)) })
            let currentTotal = (current["input_tokens"] ?? 0) + (current["output_tokens"] ?? 0)
            let priorTotal = (previous?["input_tokens"] ?? 0) + (previous?["output_tokens"] ?? 0)
            if previous != nil && currentTotal == priorTotal { return nil }
            var delta = current
            if let last = info["last_token_usage"] as? [String: Any],
               number(last, "input_tokens") + number(last, "output_tokens") > 0 {
                // A resumed/forked rollout can inherit cumulative history in its first
                // event. The last-call vector is authoritative even on that first row.
                delta = Dictionary(uniqueKeysWithValues: keys.map { ($0, number(last, $0)) })
            } else if previous != nil, currentTotal > priorTotal {
                for key in keys { delta[key] = max(0, (current[key] ?? 0) - (previous?[key] ?? 0)) }
            }
            previous = current
            sequence += 1
            let input = delta["input_tokens"] ?? 0
            let cached = min(input, delta["cached_input_tokens"] ?? 0)
            let write = min(max(0, input - cached), delta["cache_write_input_tokens"] ?? 0)
            let output = delta["output_tokens"] ?? 0
            let counts = ModelTokenCounts(input: max(0, input - cached - write), cacheRead: cached, cacheWrite: write,
                output: output, reasoning: min(output, delta["reasoning_output_tokens"] ?? 0))
            guard counts.total > 0 else { return nil }
            let identity = "\(session.isEmpty ? fileID : session)|\(stamp)|\(currentTotal)"
            return ModelUsageCall(id: hash(identity), source: source.rawValue, timestamp: timestamp, model: model, tokens: counts)
        }

        private func number(_ dictionary: [String: Any], _ key: String) -> Double {
            let value = (dictionary[key] as? NSNumber)?.doubleValue ?? 0
            return value.isFinite && value >= 0 ? value : 0
        }
        private func cleanModel(_ value: Any?) -> String {
            guard let raw = value as? String else { return "Unknown model" }
            let name = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            return name.isEmpty ? "Unknown model" : String(name.prefix(256))
        }
    }
}
