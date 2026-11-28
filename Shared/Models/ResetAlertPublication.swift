import Foundation
import CryptoKit



// MARK: - ResetAlertPublication

/// Reset events must stay deduplicated when an error or threshold temporarily
/// becomes the account's latest alert. Deterministic CloudKit IDs also make a
/// retry (or a second publisher) unable to create another push for that event.
public enum ResetAlertPublication {
    public nonisolated static func shouldPublish(
        signature: String, kind: CloudAlertKind, lastSignature: String?, resetHistory: [String]
    ) -> Bool {
        guard signature != lastSignature else { return false }
        return !(kind.isUsageReset || kind == .resetAvailable) || !resetHistory.contains(signature)
    }

    public nonisolated static func recordName(signature: String) -> String {
        let digest = SHA256.hash(data: Data(signature.utf8)).map { String(format: "%02x", $0) }.joined()
        return "alert.reset.\(digest)"
    }

    public nonisolated static func remember(_ signature: String, in history: [String]) -> [String] {
        Array((history.filter { $0 != signature } + [signature]).suffix(1_024))
    }
}

