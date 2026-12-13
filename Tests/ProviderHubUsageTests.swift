import Foundation

private enum TestFailure: Error {
    case failed(String)
}

private func expect(_ condition: @autoclosure () -> Bool, _ message: String) throws {
    guard condition() else { throw TestFailure.failed(message) }
}

private func expectEqual<T: Equatable>(_ value: T, _ expected: T, _ message: String) throws {
    guard value == expected else { throw TestFailure.failed("\(message): got \(value), expected \(expected)") }
}

@main
private struct ProviderHubUsageTests {
    static func uniqueRows(_ rows: [ProviderHubUsageRow],
                           existing: [(source: String, at: Date, output: Double, total: Double)]) throws -> [ProviderHubUsageRow] {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: directory) }
        let ledger = try ModelUsageLedger(url: directory.appendingPathComponent("test.sqlite"))
        for (index, call) in existing.enumerated() {
            try ledger.replaceFile(source: call.source, file: String(index), modified: call.at, bytes: 1, version: 1) { emit in
                try emit(ModelUsageCall(id: String(index), source: call.source, timestamp: call.at, model: "local",
                                        tokens: ModelTokenCounts(input: call.total - call.output, output: call.output)))
                return 0
            }
        }
        try ledger.importHub(replacingFrom: 0, matchWindow: ProviderHubUsageReader.matchWindow) { emit in
            for row in rows {
                var call = ProviderHubUsageReader.call(for: row, source: "hub:" + row.provider)
                call.model = row.requestID
                try emit(call, ProviderHubUsageReader.transcriptSource(for: row.provider), 0)
            }
            return "fixture"
        }
        let now = rows.map(\.timestamp).max()!.addingTimeInterval(300)
        let kept = Set(try ledger.rollups(now: now).map(\.model))
        return rows.filter { kept.contains($0.requestID) }
    }

    static func main() async throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("hub-usage-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: folder) }
        let ledgerFolder = folder.appendingPathComponent(ProviderHubUsageReader.directoryName, isDirectory: true)
        try FileManager.default.createDirectory(at: ledgerFolder, withIntermediateDirectories: true)

        let account = ProviderHubAccount(key: .primary(.claude), label: "Default", folderSHA256: "digest-primary")
        let secondary = ProviderHubAccount(key: ProviderAccountKey(providerID: .claude, slot: "media"),
                                           label: "Media", folderSHA256: "digest-media")

        // A row the CLI wrote for a folder account this app tracks, one for an
        // account it does not, and one for a plain API key.
        let rows = [
            ProviderHubUsageRow(requestID: "r1", timestamp: Date(timeIntervalSince1970: 1_700_000_000),
                                 route: "claude/opus", provider: "claude", accountID: "media", accountLabel: "Media",
                                 accountSource: "cli", folderSHA256: "digest-media",
                                 tokens: ModelTokenCounts(input: 100, output: 50), estimated: false),
            ProviderHubUsageRow(requestID: "r2", timestamp: Date(timeIntervalSince1970: 1_700_000_100),
                                 route: "claude/opus", provider: "claude", accountID: "other", accountLabel: "Other",
                                 accountSource: "cli", folderSHA256: "digest-other",
                                 tokens: ModelTokenCounts(input: 10, output: 5), estimated: false),
            ProviderHubUsageRow(requestID: "r3", timestamp: Date(timeIntervalSince1970: 1_700_000_200),
                                 route: "minimax/m2", provider: "minimax", accountID: "team", accountLabel: "Team",
                                 accountSource: "keychain", folderSHA256: nil,
                                 tokens: ModelTokenCounts(input: 7, output: 3), estimated: false)
        ]

        // The folder digest identifies the account exactly, in both apps.
        try expectEqual(ProviderHubUsageReader.source(for: rows[0], accounts: [account, secondary]),
                        "hub:claude:media", "A tracked folder account keeps its own slot")
        try expectEqual(ProviderHubUsageReader.source(for: rows[1], accounts: [account, secondary]),
                        "hub:claude", "An account this app does not track falls back to the provider")
        try expectEqual(ProviderHubUsageReader.source(for: rows[2], accounts: [account, secondary]),
                        "hub:minimax", "An API-key account without a match falls back to the provider")
        try expectEqual(ModelUsageSourceIdentity.host("hub:claude:media"), ProviderID.claude,
                        "A Hub source still knows its provider")
        try expectEqual(ModelUsageSourceIdentity.title("hub:claude:media"), "Hub · Claude · media",
                        "A Hub source names the app and the account")
        try expect(ModelUsageSourceIdentity.replacedSnapshotHost("hub:claude:media") == nil,
                   "A Hub row adds to a provider's history; it never replaces a card's own events")
        try expect(ModelUsageSourceIdentity.isHub("hub:claude") && !ModelUsageSourceIdentity.isHub("claude"),
                   "Hub sources are told apart from local log sources")

        // A request a transcript already records is the same request seen twice.
        let existing = [(source: "claude", at: Date(timeIntervalSince1970: 1_700_000_001),
                         output: 50.0, total: 150.0)]
        let unique = try uniqueRows(rows, existing: existing)
        try expectEqual(unique.count, 2, "The row a transcript already holds is dropped")
        try expect(!unique.contains { $0.requestID == "r1" }, "The duplicate row is the one dropped")

        // A transcript call absorbs one row only, so a repeated request still counts once.
        let repeated = [
            ProviderHubUsageRow(requestID: "r4", timestamp: Date(timeIntervalSince1970: 1_700_000_001),
                                 route: "claude/opus", provider: "claude", accountID: "default", accountLabel: "Default",
                                 accountSource: "cli", folderSHA256: nil,
                                 tokens: ModelTokenCounts(input: 100, output: 50), estimated: false),
            ProviderHubUsageRow(requestID: "r5", timestamp: Date(timeIntervalSince1970: 1_700_000_010),
                                 route: "claude/opus", provider: "claude", accountID: "default", accountLabel: "Default",
                                 accountSource: "cli", folderSHA256: nil,
                                 tokens: ModelTokenCounts(input: 100, output: 50), estimated: false)
        ]
        let keptRepeated = try uniqueRows(repeated, existing: existing)
        try expectEqual(keptRepeated.count, 1, "One transcript call matches one row")

        let boundary = Date(timeIntervalSince1970: 1_700_000_040)
        let calls = [(source: "claude", at: boundary.addingTimeInterval(60), output: 50.0, total: 150.0),
                     (source: "claude", at: boundary.addingTimeInterval(-60), output: 50.0, total: 150.0)]
        var pair = repeated
        pair[0].timestamp = boundary
        pair[1].timestamp = boundary.addingTimeInterval(180)
        try expectEqual(uniqueRows(pair, existing: calls).map(\.requestID), ["r5"],
                        "Equal-distance candidates in different slots keep the original input tie-break")
        try expectEqual(uniqueRows([pair[1]], existing: calls).count, 0,
                   "A call exactly 120 seconds away is still eligible")
        pair[1].timestamp.addTimeInterval(0.001)
        try expectEqual(uniqueRows([pair[1]], existing: calls).count, 1,
                        "A call just outside the matching window is kept")

        // Rows are read from Hub's monthly files, and the folder is found by name.
        let line = """
        {"schema":1,"request_id":"abc","time":"2026-11-08T01:00:00.250Z","route":"codex/gpt-6.1-sol",\
        "provider_id":"codex","account":{"id":"media","label":"Media","source":"cli","folder_sha256":"digest-media"},\
        "usage":{"input_tokens":10,"output_tokens":4,"cache_read_input_tokens":2},"estimated":false}
        """
        try line.write(to: ledgerFolder.appendingPathComponent("2026-11.jsonl"), atomically: true, encoding: .utf8)
        let files = try ProviderHubUsageReader.ledgerFiles(in: folder)
        try expectEqual(files.count, 1, "The ledger's monthly file is found")
        var parsed: [ProviderHubUsageRow] = []
        try ProviderHubUsageReader.readRows(in: files[0]) { parsed.append($0) }
        try expectEqual(parsed.count, 1, "One line is one request")
        try expectEqual(parsed[0].requestID, "abc", "The request id is kept")
        try expectEqual(parsed[0].tokens.input, 10, "Input tokens are read")
        try expectEqual(parsed[0].tokens.cacheRead, 2, "Cache reads are read")
        try expectEqual(parsed[0].tokens.output, 4, "Output tokens are read")
        try expectEqual(parsed[0].tokens.total, 16, "The disjoint categories total once")
        try expectEqual(parsed[0].folderSHA256, "digest-media", "The folder digest is read")
        try expectEqual(parsed[0].timestamp.timeIntervalSince1970, 1_794_099_600.25, "The timestamp is read to the millisecond")

        let whole = line.replacingOccurrences(of: ".250Z", with: "Z").replacingOccurrences(of: "abc", with: "last")
        let log = String(repeating: " ", count: 512 * 1024 - 15) + line + "\r\n{bad}\n\n" + whole
        try log.write(to: files[0], atomically: true, encoding: .utf8)
        var streamed: [ProviderHubUsageRow] = []
        try ProviderHubUsageReader.readRows(in: files[0]) { streamed.append($0) }
        try expectEqual(streamed.map(\.requestID), ["abc", "last"], "Chunk boundaries preserve request order")
        try expectEqual(streamed.last?.timestamp.timeIntervalSince1970, 1_794_099_600, "Whole seconds still parse")
        do {
            try ProviderHubUsageReader.readRows(in: files[0]) { _ in throw CancellationError() }
            throw TestFailure.failed("The reader swallowed cancellation")
        } catch is CancellationError {}

        // A row becomes a model usage call under its source, so the ledger counts it once.
        let call = ProviderHubUsageReader.call(for: parsed[0], source: "hub:codex")
        try expectEqual(call.id, "abc", "The request id is the call's identity")
        try expectEqual(call.source, "hub:codex", "The call keeps its source")
        try expectEqual(call.calls, 1, "A request is one call")

        try await testIncrementalScan(folder: folder, file: files[0], line: line, timestamp: parsed[0].timestamp)
        print("Provider Hub usage tests passed")
    }

    static func testIncrementalScan(folder: URL, file: URL, line: String, timestamp: Date) async throws {
        let directory = folder.appendingPathComponent("db")
        let scanner = ModelUsageLogScanner(directory: directory)
        let now = timestamp.addingTimeInterval(60)
        func scan(_ time: Date, accounts: [ProviderHubAccount] = []) async throws -> ModelUsageArchive {
            try await scanner.scan(accountRoots: [:], hubFolder: folder, hubAccounts: accounts, now: time)
        }
        func write(_ contents: String) throws { try contents.write(to: file, atomically: true, encoding: .utf8) }
        func append(_ contents: String) throws {
            let handle = try FileHandle(forWritingTo: file)
            defer { try? handle.close() }
            try handle.seekToEnd()
            try handle.write(contentsOf: Data(contents.utf8))
        }
        try write(line + "\n")
        let initial = try await scan(now)
        let ledger = try ModelUsageLedger(url: directory.appendingPathComponent("requests-v1.sqlite"))
        let generation = try ledger.generation()
        let unchanged = try await ModelUsageLogScanner(directory: directory).scan(accountRoots: [:], hubFolder: folder, now: now)
        try expectEqual(unchanged, initial, "A new scanner reuses persisted history")
        try expectEqual(ledger.generation(), generation, "Unchanged files do not rewrite the ledger")
        try expectEqual(await scanner.rollupPasses, 1, "One cold scan")

        let next = line.replacingOccurrences(of: "abc", with: "def")
        try append(next + "\n")
        try expectEqual(ModelUsageTotals(try await scan(now).buckets).requests, 2, "A suffix contributes once")
        let local = ModelUsageCall(id: "local", source: "codex", timestamp: timestamp, model: "local",
                                   tokens: ModelTokenCounts(input: 12, output: 4))
        try ledger.replaceFile(source: "codex", file: "late", modified: now, bytes: 1, version: 1) { emit in
            try emit(local)
            return 0
        }
        let matched = try await scan(now)
        try expectEqual(ModelUsageTotals(matched.buckets).requests, 2, "A late transcript absorbs exactly one old request")
        try expectEqual(ModelUsageTotals(matched.buckets.filter { $0.source == "hub:codex" }).requests, 1, "One Hub copy remains")
        let third = line.replacingOccurrences(of: "abc", with: "ghi")
        try append(String(third.prefix(45)))
        try expectEqual(ModelUsageTotals(try await scan(now).buckets).requests, 2, "A torn final line is not a request")
        try append(String(third.dropFirst(45)) + "\n")
        try expectEqual(ModelUsageTotals(try await scan(now).buckets).requests, 3, "Completing the line never reuses a match")
        try ledger.replaceFile(source: "codex", file: "late", modified: now, bytes: 0, version: 1) { _ in 0 }
        try expectEqual(ModelUsageTotals(try await scan(now).buckets).requests, 3, "Removing a transcript restores its Hub row")

        let future = next.replacingOccurrences(of: "01:00:00", with: "01:05:00")
        try write(String(repeating: " ", count: 530_000) + line + "\n" + future + "\n")
        try expectEqual(ModelUsageTotals(try await scan(now).buckets).requests, 1, "Growing rewrites replace stale rows")
        let later = now.addingTimeInterval(300)
        try expectEqual(ModelUsageTotals(try await scan(later).buckets).requests, 2, "An unchanged future row becomes current")
        let work = ProviderHubAccount(key: ProviderAccountKey(providerID: .openai, slot: "media"),
                                      label: "Media", folderSHA256: "digest-media")
        let reattributed = try await scan(later, accounts: [work])
        try expectEqual(reattributed.sources, ["hub:codex:media"], "Account changes reattribute saved calls")
        let cursor = try ledger.metaValue("hubCursor")
        do {
            try ledger.importHub(replacingFrom: 0, matchWindow: 120) { _ in throw CancellationError() }
            throw TestFailure.failed("Interrupted import succeeded")
        } catch is CancellationError {}
        try expectEqual(ledger.metaValue("hubCursor"), cursor, "Cancellation restores the checkpoint")
        try expectEqual(ModelUsageTotals(try ledger.rollups(now: later)).requests, 2, "Cancellation preserves the last good data")
        let following = file.deletingLastPathComponent().appendingPathComponent("2026-12.jsonl")
        try (third + "\n").write(to: following, atomically: true, encoding: .utf8)
        try expectEqual(ModelUsageTotals(try await scan(later, accounts: [work]).buckets).requests, 3, "A new month extends the cursor")
        try append(third + "\n")
        try expectEqual(ModelUsageTotals(try await scan(later, accounts: [work]).buckets).requests, 3, "An ID copied across months counts once")
        try write("")
        try expectEqual(ModelUsageTotals(try await scan(later, accounts: [work]).buckets).requests, 1, "A truncation replays subsequent months")
        try FileManager.default.removeItem(at: following)
        try FileManager.default.removeItem(at: file)
        try expectEqual(ModelUsageTotals(try await scan(later, accounts: [work]).buckets).requests, 0, "Removed files leave no rows")
    }
}
