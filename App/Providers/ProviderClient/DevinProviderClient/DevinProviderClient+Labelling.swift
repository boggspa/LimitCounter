import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif



// MARK: - DevinProviderClient (extension)

extension DevinProviderClient {
    /// The stable part of Devin's `"email - Display Name"` identity text,
    /// lowercased, as material for `ProviderAccountFingerprint`. The display
    /// name is left out so a renamed profile does not read as a different
    /// account. This is only ever hashed: the text itself goes into no label,
    /// signal, log line or stored field.
    static func identityComponent(from accountIdentityText: String?) -> String? {
        guard let text = accountIdentityText?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            return nil
        }
        let address = text.components(separatedBy: " - ").first ?? text
        let normalized = address.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return normalized.isEmpty ? nil : normalized
    }
    /// The hashed identity of every account in `states`, in a fixed order so
    /// the same set of accounts always hashes the same way. Nil when none of
    /// them reports an identity.
    static func accountFingerprint(for states: [DevinStateSnapshot]) -> String? {
        ProviderAccountFingerprint.make(
            providerID: .devin,
            components: states.compactMap { identityComponent(from: $0.planInfo.accountIdentityText) }.sorted()
        )
    }
    /// Accounts in the order their merged meters are numbered: by hashed
    /// identity, with accounts that report none last in the order they were
    /// read. Stable across fetches of the same account set, unlike the
    /// reader's payload-length ordering.
    static func orderedForLabelling(_ states: [DevinStateSnapshot]) -> [DevinStateSnapshot] {
        states.enumerated()
            .map { (offset: $0.offset, state: $0.element, fingerprint: accountFingerprint(for: [$0.element])) }
            .sorted { lhs, rhs in
                switch (lhs.fingerprint, rhs.fingerprint) {
                case let (left?, right?) where left != right:
                    return left < right
                case (.some, .none):
                    return true
                case (.none, .some):
                    return false
                default:
                    return lhs.offset < rhs.offset
                }
            }
            .map { $0.state }
    }
}
