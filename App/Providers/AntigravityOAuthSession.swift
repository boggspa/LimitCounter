import CryptoKit
import Foundation

// MARK: - AntigravityOAuthSession

struct AntigravityOAuthSession: Equatable {
    let accessToken: String
    let refreshToken: String?
    let expiry: Date?
}

/// The CLI session stays read-only. Reuse a renewal only while the source
/// still contains the same sign-in, including after a Keychain change.
actor AntigravityRenewedTokens {
    static let expiryBuffer: TimeInterval = 5 * 60
    private let capacity = 8 // Matches the account limit per provider.

    private struct Entry {
        let fingerprint: SHA256.Digest
        let token: String
        let expiry: Date
    }

    private var entries: [URL: Entry] = [:]

    func token(for source: URL, matching fingerprint: SHA256.Digest) -> String? {
        guard let entry = entries[source] else { return nil }
        guard entry.fingerprint == fingerprint, entry.expiry.timeIntervalSinceNow > Self.expiryBuffer else {
            entries[source] = nil
            return nil
        }
        return entry.token
    }

    func store(_ token: String, for source: URL, fingerprint: SHA256.Digest, expiry: Date) {
        guard expiry.timeIntervalSinceNow > Self.expiryBuffer else { return }
        entries = entries.filter { $0.value.expiry.timeIntervalSinceNow > Self.expiryBuffer }
        entries[source] = Entry(fingerprint: fingerprint, token: token, expiry: expiry)
        if entries.count > capacity, let earliest = entries.min(by: { $0.value.expiry < $1.value.expiry }) {
            entries[earliest.key] = nil
        }
    }

    func invalidate(_ token: String) {
        entries = entries.filter { $0.value.token != token }
    }
}
