import CryptoKit
import Foundation













// MARK: - ModelUsageArchive

nonisolated struct ModelUsageArchive: Codable, Equatable, Sendable {
    /// Schema 2 adds unsplit/inferred rows, cost ranges and sources beyond Codex and Claude.
    static let schemaVersion = 2
    static let supportedVersions = 1...schemaVersion
    /// The only sources a schema 1 reader can attribute correctly.
    static let legacySources: Set<String> = ["codex", "claude"]
    var version = schemaVersion
    var rateVersion = ModelRateCatalog.revision
    var generatedAt = Date()
    var buckets: [ModelUsageRollup] = []
    var coverage: [ModelUsageCoverage] = []

    static let empty = ModelUsageArchive(generatedAt: .distantPast)
    var sources: [String] { Array(Set(buckets.map(\.source) + coverage.map(\.source))).sorted() }

    /// Schema 1 copy for builds that map every non-Codex source to Claude.
    var legacySubset: ModelUsageArchive {
        var copy = self
        copy.version = 1
        copy.buckets = buckets.filter { Self.legacySources.contains($0.source) && !$0.inferred }
        copy.coverage = coverage.filter { Self.legacySources.contains($0.source) }
        return copy
    }

    func hasSameContent(as other: Self) -> Bool {
        func stableCoverage(_ values: [ModelUsageCoverage]) -> [ModelUsageCoverage] {
            values.map { value in
                var copy = value; copy.scannedAt = .distantPast; return copy
            }.sorted { $0.source < $1.source }
        }
        return version == other.version && rateVersion == other.rateVersion && buckets == other.buckets
            && stableCoverage(coverage) == stableCoverage(other.coverage)
    }

    /// Fifteen-minute vendor totals keep the widget independent of the full request archive.
    func heatmapHistory(now: Date) -> ActivityHeatmapHistory {
        struct Key: Hashable {
            let host: ProviderID
            let modelGroup: String
            let slot: Int
            let coverage: ActivityHeatmapHistory.Coverage
        }
        let cutoff = now.addingTimeInterval(-31 * 86400)
        var slots: [Key: ActivityHeatmapHistory.Slot] = [:]
        for row in buckets where row.start >= cutoff && row.start <= now && row.tokens.total > 0 {
            guard let host = ModelUsageSourceIdentity.host(row.source) else { continue }
            let coverage: ActivityHeatmapHistory.Coverage
            if ModelUsageSourceIdentity.replacedSnapshotHost(row.source) != nil { coverage = .provider }
            else if ModelUsageSourceIdentity.isHub(row.source) { coverage = .additional }
            else if ["antigravity", "grok", "mistral"].contains(row.source) { coverage = .interval }
            else { continue }
            let slot = Int(floor(row.start.timeIntervalSince1970 / 900))
            let modelGroup = coverage == .interval ? row.model : ModelUsageDisplayIdentity.provider(model: row.model, source: host.rawValue)
            let key = Key(host: host, modelGroup: modelGroup, slot: slot, coverage: coverage)
            slots[key, default: .init(host: host, model: row.model,
                start: Date(timeIntervalSince1970: Double(slot) * 900), tokens: 0, coverage: coverage)].tokens += row.tokens.total
        }
        return ActivityHeatmapHistory(slots: Array(slots.values))
    }

    func selected(source: String, now: Date, window: ModelUsageWindow) -> [ModelUsageRollup] {
        // Include a boundary bucket as a whole; the UI discloses five-minute precision.
        let cutoff = now.addingTimeInterval(-window.seconds)
        return buckets.filter { $0.source == source && $0.start <= now && $0.start.addingTimeInterval(Double($0.seconds)) > cutoff }
    }

    func validated() throws -> Self {
        guard Self.supportedVersions.contains(version), buckets.count <= 500_000,
              buckets.allSatisfy({ row in
                  row.tokens.isValid && row.model.count <= 256 && row.source.count <= 80
                    && [300, 3600].contains(row.seconds) && row.requests >= 0
                    && row.runs >= 0 && row.runs <= row.requests
                    && row.pricedRequests >= 0 && row.pricedRequests <= row.requests
                    && row.estimatedUSD.isFinite && row.estimatedUSD >= 0
                    && row.pricedTokens.isFinite && row.pricedTokens >= 0
                    && row.rangedTokens.isFinite && row.rangedTokens >= 0
                    && row.pricedTokens + row.rangedTokens <= row.tokens.total + 0.001
                    && row.rangeLowUSD.isFinite && row.rangeHighUSD.isFinite && row.rangeLowUSD >= 0
                    && row.rangeLowUSD <= row.rangeHighUSD + 0.000001
              }) else { throw ModelUsageError.invalidArchive }
        return self
    }

    static func decode(_ data: Data) throws -> Self {
        guard data.count <= 80_000_000 else { throw ModelUsageError.invalidArchive }
        return try JSONDecoder().decode(Self.self, from: data).validated()
    }

    /// Keep filtering, encoding and hashing off the UI actor. Build one asset
    /// at a time so the compatibility copy never overlaps the current payload.
    func cloudAsset(legacy: Bool) async throws -> (payload: Data, hash: String, version: Int) {
        try await Task.detached(priority: .utility) {
            try autoreleasepool {
                let archive = legacy ? legacySubset : self
                let payload = try archive.cloudEncoded()
                let hash = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
                return (payload, hash, archive.version)
            }
        }.value
    }

    /// Versioned compressed transport for CKAsset, independent of quota payloads.
    func cloudEncoded() throws -> Data {
        _ = try validated()
        let encoder = JSONEncoder(); encoder.outputFormatting = [.sortedKeys]
        let data = try encoder.encode(self)
        guard data.count <= 80_000_000 else { throw ModelUsageError.invalidArchive }
        var result = Data("LCMA1".utf8)
        result.append(try (data as NSData).compressed(using: .lzfse) as Data)
        return result
    }

    static func decodeCloud(_ data: Data) throws -> Self {
        guard data.count <= 80_000_000 else { throw ModelUsageError.invalidArchive }
        if data.prefix(5) == Data("LCMA1".utf8) {
            let inflated = try (Data(data.dropFirst(5)) as NSData).decompressed(using: .lzfse) as Data
            return try decode(inflated)
        }
        // Accept the uncompressed first-generation JSON representation too.
        return try decode(data)
    }
}

