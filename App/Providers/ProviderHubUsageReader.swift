import Foundation
import CryptoKit



/// Reads Provider Hub's permanent usage ledger into this app's model usage ledger.
enum ProviderHubUsageReader {
    /// The folder inside Provider Hub's state directory that holds the ledger.
    static let directoryName = "usage-ledger"
    /// The source prefix every row this reader writes carries.
    static let sourcePrefix = "hub:"
    /// How close two records must be to be the same request. The provider reports
    /// both sides, so the tokens have to agree as well as the moment.
    static let matchWindow: TimeInterval = 120

    /// The ledger files in a Provider Hub state folder, oldest name first.
    static func ledgerFiles(in stateFolder: URL) -> [URL] {
        let folder = stateFolder.appendingPathComponent(directoryName, isDirectory: true)
        let contents = (try? FileManager.default.contentsOfDirectory(at: folder, includingPropertiesForKeys: nil)) ?? []
        return contents
            .filter { $0.lastPathComponent.hasSuffix(".jsonl") }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
    }

    /// The rows a ledger file holds, in the order it wrote them.
    static func rows(in file: URL) -> [ProviderHubUsageRow] {
        guard let text = try? String(contentsOf: file, encoding: .utf8) else { return [] }
        return text.split(separator: "\n", omittingEmptySubsequences: true).compactMap { line in
            guard let data = line.data(using: .utf8),
                  let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let requestID = object["request_id"] as? String, !requestID.isEmpty,
                  let time = object["time"] as? String, let timestamp = parseTime(time),
                  let route = object["route"] as? String else { return nil }
            let account = object["account"] as? [String: Any] ?? [:]
            let usage = object["usage"] as? [String: Any] ?? [:]
            var tokens = ModelTokenCounts()
            tokens.input = number(usage["input_tokens"])
            tokens.cacheRead = number(usage["cache_read_input_tokens"])
            tokens.cacheWrite = number(usage["cache_creation_input_tokens"])
            tokens.output = number(usage["output_tokens"])
            // Reasoning is a subset of the output, never an addition to it.
            tokens.reasoning = number(usage["reasoning_output_tokens"])
            return ProviderHubUsageRow(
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
            )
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
        let provider = ProviderAccountKey(providerID: ModelUsageSourceIdentity.hubHost(row.provider) ?? .openai,
                                          slot: ProviderAccountKey.primarySlot)
        let candidates = accounts.filter { $0.key.providerID == provider.providerID }
        if let digest = row.folderSHA256, !digest.isEmpty {
            if let match = candidates.first(where: { $0.folderSHA256 == digest }) { return match }
            if row.accountID == "default" { return candidates.first { $0.key.isPrimary } }
            return nil
        }
        if row.accountID == "default" { return candidates.first { $0.key.isPrimary } }
        if let match = candidates.first(where: { $0.label == row.accountLabel && !$0.key.isPrimary }) { return match }
        return nil
    }

    /// The rows that no transcript already records, and the source each belongs under.
    ///
    /// Provider Hub serves the same requests the Codex and Claude CLIs write
    /// to their own logs, so a row whose provider, moment and tokens match a
    /// transcript call is the same request seen twice. Each transcript call
    /// absorbs one row only, so a repeated request still counts once.
    static func uniqueRows(_ rows: [ProviderHubUsageRow],
                            existing: [(source: String, at: Date, output: Double, total: Double)]) -> [ProviderHubUsageRow] {
        guard !rows.isEmpty else { return [] }
        struct Slot: Hashable {
            let source: String
            let time: Double
        }

        let sources = Set(rows.compactMap { transcriptSource(for: $0.provider) })
        var bySlot: [Slot: [Int]] = [:]
        for (index, call) in existing.enumerated() where sources.contains(call.source) {
            let time = floor(call.at.timeIntervalSince1970 / matchWindow)
            bySlot[Slot(source: call.source, time: time), default: []].append(index)
        }

        var taken = Set<Int>()
        return rows.filter { row in
            guard let source = transcriptSource(for: row.provider) else { return true }
            let time = floor(row.timestamp.timeIntervalSince1970 / matchWindow)
            let outputTolerance = max(1, row.tokens.output * 0.01)
            let totalTolerance = max(16, row.tokens.total * 0.01)
            var bestIndex = Int.max
            var bestDistance = TimeInterval.infinity
            // Every match within 120 seconds lies in this slot or a neighbour.
            // Keep the original input order as the tie-breaker across slots.
            for neighbour in [time - 1, time, time + 1] {
                guard let candidates = bySlot[Slot(source: source, time: neighbour)] else { continue }
                for index in candidates where !taken.contains(index) {
                    let call = existing[index]
                    let distance = abs(call.at.timeIntervalSince(row.timestamp))
                    guard distance <= matchWindow,
                          abs(call.output - row.tokens.output) <= outputTolerance,
                          abs(call.total - row.tokens.total) <= totalTolerance else { continue }
                    if distance < bestDistance || (distance == bestDistance && index < bestIndex) {
                        bestDistance = distance
                        bestIndex = index
                    }
                }
            }
            guard bestIndex != Int.max else { return true }
            taken.insert(bestIndex)
            return false
        }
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

    private static func parseTime(_ text: String) -> Date? {
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let date = formatter.date(from: text) { return date }
        formatter.formatOptions = [.withInternetDateTime]
        return formatter.date(from: text)
    }
}

