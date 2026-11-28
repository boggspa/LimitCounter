import Combine
import Foundation


// MARK: - QuotaResetDetector (extension)

extension QuotaResetDetector {
    /// Keyed by account, not provider: two accounts of one provider resetting
    /// in the same second are two events, and the primary account's ids are
    /// exactly what they were before accounts existed.
    static func eventID(_ account: ProviderAccountKey, _ label: String, _ kind: QuotaResetKind, _ at: Date) -> String {
        "\(account.rawValue)|\(label.lowercased())|\(kind.rawValue)|\(Int(at.timeIntervalSince1970))"
    }
    static func percent(_ fraction: Double) -> Int {
        Int((min(max(fraction, 0), 1) * 100).rounded())
    }
    static func clockString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .none
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
    static func dateString(_ date: Date) -> String {
        let formatter = DateFormatter()
        formatter.dateStyle = .medium
        formatter.timeStyle = .short
        return formatter.string(from: date)
    }
}
