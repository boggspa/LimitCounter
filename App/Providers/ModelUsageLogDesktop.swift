import Foundation

/// Both desktop readers stay within the selected folder. Enumerating known directories
/// avoids walking Antigravity workspaces, Vibe plugins and content-addressed chunks.
nonisolated enum DesktopUsageLogs {
    static func files(source: LocalModelUsageSource, root: URL, failed: inout Int) -> [URL] {
        let manager = FileManager.default
        func children(_ folder: URL) -> [URL] {
            do {
                return try manager.contentsOfDirectory(at: folder, includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
                                                       options: [.skipsHiddenFiles]).filter {
                    guard let info = try? $0.resourceValues(forKeys: [.isDirectoryKey, .isSymbolicLinkKey]) else { return false }
                    return info.isDirectory == true && info.isSymbolicLink != true
                }
            } catch let error as CocoaError where error.code == .fileReadNoSuchFile { return [] }
            catch { failed += 1; return [] }
        }
        func firstFile(in folder: URL, names: [String]) -> URL? {
            names.lazy.map { folder.appendingPathComponent($0) }.first { manager.fileExists(atPath: $0.path) }
        }

        if source == .antigravity {
            let brain: URL
            switch root.lastPathComponent {
            case ".gemini": brain = root.appendingPathComponent("antigravity/brain")
            case "antigravity": brain = root.appendingPathComponent("brain")
            case "brain": brain = root
            default: return []
            }
            return children(brain).compactMap { conversation in
                guard UUID(uuidString: conversation.lastPathComponent) != nil else { return nil }
                return firstFile(in: conversation.appendingPathComponent(".system_generated/logs"),
                                 names: ["transcript.jsonl", "transcript_full.jsonl"])
            }
        }

        let sessions: URL
        switch root.lastPathComponent {
        case "meta.json": sessions = root.deletingLastPathComponent().deletingLastPathComponent()
        case "logs": sessions = root.appendingPathComponent("session")
        case "session", "unified": sessions = root
        default: sessions = root.appendingPathComponent("logs/session")
        }
        func unifiedFiles(in folder: URL) -> [URL] {
            children(folder).compactMap { firstFile(in: $0, names: ["CURRENT", "listing-summary.json", "meta.json"]) }
        }
        if sessions.lastPathComponent == "unified" { return unifiedFiles(in: sessions) }
        return children(sessions).flatMap { folder -> [URL] in
            if folder.lastPathComponent == "unified" { return unifiedFiles(in: folder) }
            return [firstFile(in: folder, names: ["meta.json"])].compactMap { $0 }
        }
    }
}

nonisolated enum AntigravityTranscriptParser {
    static func read(url: URL, emit: (ModelUsageCall) throws -> Void) throws -> Int {
        let times = ModelUsageTimestamps()
        let conversation = url.deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().lastPathComponent
        return try ModelUsageLogParser.readLines(url: url) { step in
            guard let index = step["step_index"] as? Int, index >= 0,
                  let timestamp = times.date(step["created_at"]) else { return }
            func count(_ key: String) -> Double { TaskWraithUsageParser.number(step[key]) ?? 0 }
            // Antigravity reports uncached input and cached reads as separate quantities.
            let tokens = ModelTokenCounts(input: count("input_tokens"), cacheRead: count("cache_read_tokens"),
                                          cacheWrite: count("cache_write_tokens"), output: count("output_tokens"))
            guard tokens.isValid, tokens.total > 0 else { return }
            let model = TaskWraithUsageParser.text(step["model"]) ?? "Unknown model"
            try emit(ModelUsageCall(id: ModelUsageLogParser.hash("antigravity|\(conversation)|\(index)"),
                                    source: "antigravity", timestamp: timestamp, model: String(model.prefix(256)), tokens: tokens))
        }
    }
}

nonisolated enum VibeDesktopUsageParser {
    private struct Session: Decodable {
        let id: String
        let createdAt: Double
        let updatedAt: Double?
        let tokenUsage: Usage?
    }
    private struct Usage: Decodable {
        let inputTokens, outputTokens, totalTokens, cachedInputTokens: Double?
    }
    private struct Listing: Decodable {
        struct Entry: Decodable {
            struct Metadata: Decodable { let active_model: String? }
            let session: Session
            let metadata: Metadata?
        }
        let entry: Entry
    }
    private struct Current: Decodable { let generation: String }
    private struct Projection: Decodable {
        struct Snapshot: Decodable { let session: Session }
        let snapshot: Snapshot
    }

    private struct Reading: Codable {
        let id: String
        let updated: Date
        let tokens: ModelTokenCounts
    }
    private struct Metadata: Decodable {
        struct Config: Decodable { let active_model: String? }
        let config: Config?
    }

    static func read(url: URL, ledger: ModelUsageLedger, fileID: String, emit: (ModelUsageCall) throws -> Void) throws -> Int {
        let folder = url.deletingLastPathComponent()
        let decoder = JSONDecoder()
        let listingURL = folder.appendingPathComponent("listing-summary.json")
        let listing = try? decoder.decode(Listing.self, from: Data(contentsOf: listingURL))
        let session: Session
        if url.lastPathComponent == "CURRENT" {
            let current = try decoder.decode(Current.self, from: Data(contentsOf: url))
            guard !current.generation.isEmpty, current.generation.utf8.allSatisfy({ (48...57).contains($0) }) else {
                throw ModelUsageError.incompleteFile
            }
            let projection = folder.appendingPathComponent("generations/\(current.generation)/projection-state.json")
            session = try decoder.decode(Projection.self, from: Data(contentsOf: projection)).snapshot.session
        } else if let listing {
            session = listing.entry.session
        } else { throw ModelUsageError.incompleteFile }

        guard !session.id.isEmpty, session.createdAt > 0 else { throw ModelUsageError.incompleteFile }
        guard let usage = session.tokenUsage else {
            // An in-progress projection can temporarily omit usage.
            try ledger.replayPreviousFile(emit)
            return 0
        }
        let input = max(0, usage.inputTokens ?? 0), output = max(0, usage.outputTokens ?? 0)
        let cached = min(input, max(0, usage.cachedInputTokens ?? 0))
        let tokens = ModelTokenCounts(input: input - cached, cacheRead: cached, output: output,
                                      unsplit: max(0, (usage.totalTokens ?? 0) - input - output))
        guard tokens.isValid else { throw ModelUsageError.incompleteFile }
        let started = Date(timeIntervalSince1970: session.createdAt / 1000)
        let updated = max(started, Date(timeIntervalSince1970: (session.updatedAt ?? session.createdAt) / 1000))
        let id = ModelUsageLogParser.hash("mistral|\(session.id)")
        let key = "vibe-count:" + fileID
        let previous = try ledger.metaValue(key).flatMap { try? decoder.decode(Reading.self, from: Data($0.utf8)) }
        let listedModel = listing?.entry.session.id == session.id ? listing?.entry.metadata?.active_model : nil
        let model = TaskWraithUsageParser.text(listedModel) ?? {
            guard let data = try? Data(contentsOf: folder.appendingPathComponent("meta.json")),
                  let meta = try? decoder.decode(Metadata.self, from: data) else { return "Unknown model" }
            return TaskWraithUsageParser.text(meta.config?.active_model) ?? "Unknown model"
        }()
        var call = ModelUsageCall(id: id, source: "mistral", timestamp: started, model: String(model.prefix(256)), tokens: tokens, calls: 0)
        let reading = Reading(id: id, updated: updated, tokens: tokens)
        if let previous, previous.id == id {
            if updated < previous.updated {
                try ledger.replayPreviousFile(emit)
                return 0
            }
            if tokens == previous.tokens {
                try ledger.replayPreviousFile(emit)
                try ledger.setMetaValue(String(decoding: try JSONEncoder().encode(reading), as: UTF8.self), for: key)
                return 0
            }
            let old = previous.tokens
            let delta = ModelTokenCounts(input: tokens.input - old.input, cacheRead: tokens.cacheRead - old.cacheRead,
                                         output: tokens.output - old.output, unsplit: tokens.unsplit - old.unsplit)
            if delta.isValid {
                try ledger.replayPreviousFile(emit)
                if old.total > 0 { call.id = ModelUsageLogParser.hash("\(id)|\(tokens.total)") }
                call.timestamp = updated
                call.tokens = delta
                call.continuesRun = old.total > 0
            }
            // If the provider corrects its counters downward, replace the session
            // with the corrected reading. Negative usage is never emitted.
        }
        if call.tokens.total > 0 { try emit(call) }
        let data = try JSONEncoder().encode(reading)
        try ledger.setMetaValue(String(decoding: data, as: UTF8.self), for: key)
        return 0
    }
}
