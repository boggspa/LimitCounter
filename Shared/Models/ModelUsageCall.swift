import Foundation







// MARK: - ModelUsageCall

/// Local-only normalized record. IDs are one-way hashes; no prompts, paths or credentials.
nonisolated struct ModelUsageCall: Sendable {
    var id: String
    var source: String
    var timestamp: Date
    var model: String
    var tokens: ModelTokenCounts
    /// Catalog identity used for pricing when it differs from the display model.
    var rateModel: String? = nil
    /// API calls this record covers; 0 when the source does not say (a whole agent run).
    var calls = 1
    /// Counts are a local estimate (for example characters ÷ 4), not provider-reported.
    var inferred = false
    /// An observed increase of a session already counted as one run.
    var continuesRun = false
}


// MARK: - ModelUsageCall

nonisolated extension ModelUsageCall: Codable {
    private enum CodingKeys: String, CodingKey { case id, source, timestamp, model, tokens, rateModel, calls, inferred, continuesRun }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(id: try values.decode(String.self, forKey: .id), source: try values.decode(String.self, forKey: .source),
            timestamp: try values.decode(Date.self, forKey: .timestamp), model: try values.decode(String.self, forKey: .model),
            tokens: try values.decode(ModelTokenCounts.self, forKey: .tokens),
            rateModel: try values.decodeIfPresent(String.self, forKey: .rateModel),
            calls: try values.decodeIfPresent(Int.self, forKey: .calls) ?? 1,
            inferred: try values.decodeIfPresent(Bool.self, forKey: .inferred) ?? false,
            continuesRun: try values.decodeIfPresent(Bool.self, forKey: .continuesRun) ?? false)
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(id, forKey: .id); try values.encode(source, forKey: .source)
        try values.encode(timestamp, forKey: .timestamp); try values.encode(model, forKey: .model)
        try values.encode(tokens, forKey: .tokens)
        try values.encodeIfPresent(rateModel, forKey: .rateModel)
        if calls != 1 { try values.encode(calls, forKey: .calls) }
        if continuesRun { try values.encode(true, forKey: .continuesRun) }
        if inferred { try values.encode(inferred, forKey: .inferred) }
    }
}

