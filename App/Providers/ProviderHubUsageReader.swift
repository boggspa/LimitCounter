import Foundation
import CryptoKit



/// Reads Provider Hub's permanent usage ledger into this app's model usage ledger.
nonisolated enum ProviderHubUsageReader {
    /// The folder inside Provider Hub's state directory that holds the ledger.
    static let directoryName = "usage-ledger"
    /// The source prefix every row this reader writes carries.
    static let sourcePrefix = "hub:"
    /// How close two records must be to be the same request. The provider reports
    /// both sides, so the tokens have to agree as well as the moment.
    static let matchWindow: TimeInterval = 120

    /// The ledger files in a Provider Hub state folder, oldest name first.
    static func ledgerFiles(in stateFolder: URL) throws -> [URL] {
        let folder = stateFolder.appendingPathComponent(directoryName, isDirectory: true)
        let contents: [URL]
        do { contents = try FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil) }
        catch CocoaError.fileReadNoSuchFile { return [] }
        return contents
            .filter { $0.lastPathComponent.hasSuffix(".jsonl") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// The rows a ledger file holds, in the order it wrote them.
    static func readRows(in file: URL, emit: (ProviderHubUsageRow) throws -> Void) throws {
        try readRows(in: file, offset: 0, end: nil) { row, _ in try emit(row) }
    }

    static func readRows(in file: URL, offset: Int, end: Int?,
                         emit: (ProviderHubUsageRow, Int) throws -> Void) throws {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let whole = ISO8601DateFormatter()
        _ = try ModelUsageLogParser.readPositionedLines(url: file, offset: offset, end: end) { object, position in
            guard let requestID = object["request_id"] as? String, !requestID.isEmpty,
                  let time = object["time"] as? String,
                  let timestamp = fractional.date(from: time) ?? whole.date(from: time),
                  let route = object["route"] as? String else { return }
            let account = object["account"] as? [String: Any] ?? [:]
            let usage = object["usage"] as? [String: Any] ?? [:]
            var tokens = ModelTokenCounts()
            tokens.input = number(usage["input_tokens"])
            tokens.cacheRead = number(usage["cache_read_input_tokens"])
            tokens.cacheWrite = number(usage["cache_creation_input_tokens"])
            tokens.output = number(usage["output_tokens"])
            // Reasoning is a subset of the output, never an addition to it.
            tokens.reasoning = number(usage["reasoning_output_tokens"])
            try emit(ProviderHubUsageRow(
                requestID: requestID,
                timestamp: timestamp,
                route: route,
                provider: object["provider_id"] as? String ?? "",
                accountID: account["id"] as? String ?? "unknown",
                accountLabel: account["label"] as? String ?? "Unknown",
                accountSource: account["source"] as? String ?? "unknown",
                folderSHA256: account["folder_sha256"] as? String,
                tokens: tokens,
                estimated: (object["estimated"] as? Bool) ?? false
            ), position)
        }
    }

    /// The ledger source a row belongs under: the provider Hub served, and the
    /// account when the row names one this app tracks.
    static func source(for row: ProviderHubUsageRow, accounts: [ProviderHubAccount]) -> String {
        let provider = row.provider.isEmpty ? "unknown" : row.provider
        guard let account = account(for: row, accounts: accounts) else {
            return sourcePrefix + provider
        }
        if account.key.isPrimary { return sourcePrefix + provider }
        return sourcePrefix + provider + ":" + account.key.slot
    }

    /// The Limit Counter account a row belongs to, if one matches.
    ///
    /// A folder account matches on the digest of its config folder, which is
    /// exact: the same folder the user granted to both apps. An API-key
    /// account matches on its label. A row with no match belongs to the
    /// provider's primary account when it is the default one, and to no
    /// account of this app otherwise, so it keeps Hub's own account name.
    static func account(for row: ProviderHubUsageRow, accounts: [ProviderHubAccount]) -> ProviderHubAccount? {
        let provider = ModelUsageSourceIdentity.hubHost(row.provider) ?? .openai
        let candidates = accounts.lazy.filter { $0.key.providerID == provider }
        if let digest = row.folderSHA256, !digest.isEmpty {
            if let match = candidates.first(where: { $0.folderSHA256 == digest }) { return match }
            if row.accountID == "default" { return candidates.first { $0.key.isPrimary } }
            return nil
        }
        if row.accountID == "default" { return candidates.first { $0.key.isPrimary } }
        if let match = candidates.first(where: { $0.label == row.accountLabel && !$0.key.isPrimary }) { return match }
        return nil
    }

    /// The local log source that records a provider's CLI calls, if this app reads one.
    static func transcriptSource(for provider: String) -> String? {
        switch provider {
        case "codex", "claude", "gemini", "grok", "kimi", "mistral", "antigravity": return provider
        default: return nil
        }
    }

    /// A ledger row as a model usage call, under the source it belongs to.
    static func call(for row: ProviderHubUsageRow, source: String) -> ModelUsageCall {
        ModelUsageCall(
            id: row.requestID,
            source: source,
            timestamp: row.timestamp,
            model: row.route,
            tokens: row.tokens,
            rateModel: row.route,
            calls: 1,
            inferred: row.estimated
        )
    }

    /// The SHA-256 of a config folder's resolved path, the way Provider Hub names it.
    static func folderDigest(_ url: URL) -> String {
        let resolved = url.resolvingSymlinksInPath().standardizedFileURL.path
        return SHA256.hash(data: Data(resolved.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    private static func number(_ value: Any?) -> Double {
        if let double = value as? Double { return double >= 0 ? double : 0 }
        if let int = value as? Int { return int >= 0 ? Double(int) : 0 }
        return 0
    }
}

