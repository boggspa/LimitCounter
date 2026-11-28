import Foundation








// MARK: - AntigravityCodeAssistMetadata

struct AntigravityCodeAssistMetadata: Decodable {
    struct Tier: Decodable {
        let name: String?
    }

    let cloudaicompanionProject: String?
    let currentTier: Tier?
    let paidTier: Tier?

    var planName: String? {
        paidTier?.name?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
            ?? currentTier?.name?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty
    }
}

