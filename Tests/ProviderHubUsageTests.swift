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
    static func main() throws {
        let folder = URL(fileURLWithPath: NSTemporaryDirectory()).appendingPathComponent("hub-usage-\(UUID().uuidString)")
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
        let unique = ProviderHubUsageReader.uniqueRows(rows, existing: existing)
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
        let keptRepeated = ProviderHubUsageReader.uniqueRows(repeated, existing: existing)
        try expectEqual(keptRepeated.count, 1, "One transcript call matches one row")

        let boundary = Date(timeIntervalSince1970: 1_700_000_040)
        let calls = [(source: "claude", at: boundary.addingTimeInterval(60), output: 50.0, total: 150.0),
                     (source: "claude", at: boundary.addingTimeInterval(-60), output: 50.0, total: 150.0)]
        var pair = repeated
        pair[0].timestamp = boundary
        pair[1].timestamp = boundary.addingTimeInterval(180)
        try expectEqual(ProviderHubUsageReader.uniqueRows(pair, existing: calls).map(\.requestID), ["r5"],
                        "Equal-distance candidates in different slots keep the original input tie-break")
        try expect(ProviderHubUsageReader.uniqueRows([pair[1]], existing: calls).isEmpty,
                   "A call exactly 120 seconds away is still eligible")
        pair[1].timestamp.addTimeInterval(0.001)
        try expectEqual(ProviderHubUsageReader.uniqueRows([pair[1]], existing: calls).count, 1,
                        "A call just outside the matching window is kept")

        // Rows are read from Hub's monthly files, and the folder is found by name.
        let line = """
        {"schema":1,"request_id":"abc","time":"2026-11-08T01:00:00.250Z","route":"codex/gpt-6.1-sol",\
        "provider_id":"codex","account":{"id":"media","label":"Media","source":"cli","folder_sha256":"digest-media"},\
        "usage":{"input_tokens":10,"output_tokens":4,"cache_read_input_tokens":2},"estimated":false}
        """
        try line.write(to: ledgerFolder.appendingPathComponent("2026-11.jsonl"), atomically: true, encoding: .utf8)
        let files = ProviderHubUsageReader.ledgerFiles(in: folder)
        try expectEqual(files.count, 1, "The ledger's monthly file is found")
        let parsed = ProviderHubUsageReader.rows(in: files[0])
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

        try? FileManager.default.removeItem(at: folder)
        print("Provider Hub usage tests passed")
    }
}
