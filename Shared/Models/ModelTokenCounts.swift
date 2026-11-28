import Foundation


/// Split-only rows encode exactly as before, so older readers keep decoding them.

// MARK: - ModelTokenCounts

/// Disjoint token categories. Reasoning is a subset of output, never added to total.
/// `unsplit` tokens were measured but their category was not reported; they count
/// toward the total, yet support only a bounded cost range.
nonisolated struct ModelTokenCounts: Hashable, Sendable {
    var input: Double = 0
    var cacheRead: Double = 0
    var cacheWrite: Double = 0
    var output: Double = 0
    var reasoning: Double = 0
    var unsplit: Double = 0

    var prompt: Double { input + cacheRead + cacheWrite }
    var total: Double { prompt + output + unsplit }
    var isValid: Bool { [input, cacheRead, cacheWrite, output, reasoning, unsplit].allSatisfy { $0.isFinite && $0 >= 0 } }

    mutating func add(_ other: Self) {
        input += other.input; cacheRead += other.cacheRead; cacheWrite += other.cacheWrite
        output += other.output; reasoning += other.reasoning; unsplit += other.unsplit
    }
}


// MARK: - ModelTokenCounts

/// Split-only rows encode exactly as before, so older readers keep decoding them.
nonisolated extension ModelTokenCounts: Codable {
    private enum CodingKeys: String, CodingKey { case input, cacheRead, cacheWrite, output, reasoning, unsplit }

    init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        self.init(input: try values.decode(Double.self, forKey: .input), cacheRead: try values.decode(Double.self, forKey: .cacheRead),
            cacheWrite: try values.decode(Double.self, forKey: .cacheWrite), output: try values.decode(Double.self, forKey: .output),
            reasoning: try values.decode(Double.self, forKey: .reasoning), unsplit: try values.decodeIfPresent(Double.self, forKey: .unsplit) ?? 0)
    }

    func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        try values.encode(input, forKey: .input); try values.encode(cacheRead, forKey: .cacheRead)
        try values.encode(cacheWrite, forKey: .cacheWrite); try values.encode(output, forKey: .output)
        try values.encode(reasoning, forKey: .reasoning)
        if unsplit != 0 { try values.encode(unsplit, forKey: .unsplit) }
    }
}

