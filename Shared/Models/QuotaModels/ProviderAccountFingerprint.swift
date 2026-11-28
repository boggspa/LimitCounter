import CryptoKit
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif


// MARK: - ProviderAccountFingerprint

/// Opaque identity of the account behind a reading, for noticing that the same
/// slot now holds a different account. Hashed so a stored snapshot never carries
/// an email, organisation name or account UUID.
public enum ProviderAccountFingerprint {
    public static func make(providerID: ProviderID, components: [String]) -> String? {
        let cleaned = components
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !cleaned.isEmpty else { return nil }
        let material = ([providerID.rawValue] + cleaned).joined(separator: "|")
        let digest = SHA256.hash(data: Data(material.utf8))
        return String(digest.map { String(format: "%02x", $0) }.joined().prefix(16))
    }

    /// Whether a change of fingerprint between two readings of the same slot
    /// means a different account is now signed in. Either side missing is not
    /// evidence of anything: providers that expose no identity never gate.
    public static func indicatesAccountChange(previous: String?, current: String?) -> Bool {
        guard let previous, let current, !previous.isEmpty, !current.isEmpty else { return false }
        return previous != current
    }
}

