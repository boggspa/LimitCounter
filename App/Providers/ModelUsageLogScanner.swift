import Foundation
import CryptoKit

/// Owns the local ledger off the main actor. Only callers holding an existing folder
/// grant may supply roots; this type never discovers home folders or reads credentials.
actor ModelUsageLogScanner {
    static let shared = ModelUsageLogScanner()
    /// Bump a source's version when its parser's output changes, so cached files re-parse.
    static func parserVersion(_ source: LocalModelUsageSource) -> Int {
        switch source {
        case .taskwraith, .mistral, .grok: return 2
        default: return 1
        }
    }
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
                let unifiedVibe = source == .mistral && file.0.lastPathComponent != "meta.json"
                // Two grants or two retained generations of one unified session share a counter.
                let identity = unifiedVibe ? "vibe-unified|" + file.0.deletingLastPathComponent().lastPathComponent : file.0.standardizedFileURL.path
                let key = ModelUsageLogParser.hash(identity)
                let version = Self.parserVersion(source)
                if try ledger.isCurrent(source: source.rawValue, file: key, modified: file.1, bytes: file.2, version: version) { continue }
                if Date().timeIntervalSince(reported) >= 2 {
                    reported = Date()
                    await progress("\(source.title) · \(index + 1) of \(files.count) logs")
                }
                do {
                    try ledger.replaceFile(source: source.rawValue, file: key, modified: file.1, bytes: file.2, version: version) { emit in
                        let malformed: Int
                        if unifiedVibe {
                            malformed = try VibeDesktopUsageParser.read(url: file.0, ledger: ledger, fileID: key, emit: emit)
                        } else {
                            malformed = try Self.parse(file.0, source: source, fileID: key, emit: emit)
                        }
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
            if archive.hasSameContent(as: previousArchive) {
                // Existing installations can have a current archive from before widget history existed.
                if !FileManager.default.fileExists(atPath: directory.appendingPathComponent(ActivityHeatmapHistory.filename).path) {
                    try ModelUsageArchiveStore.writeHeatmap(previousArchive, to: directory)
                }
                return previousArchive
            }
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
            folders = [folder.lastPathComponent == "sessions" ? folder : folder.appendingPathComponent("sessions")]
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
        case .mistral, .antigravity:
            return DesktopUsageLogs.files(source: source, root: root, failed: &failed).compactMap(entry)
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


}

