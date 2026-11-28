import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif

// MARK: - Codex Session Client

/// Who a Codex token belongs to, read from the ChatGPT claims the access token
/// carries. `accountID` is the ChatGPT workspace, which everyone in a Team
/// workspace shares; `accountUserID` is the person within it.
// MARK: - CodexAccountIdentity
nonisolated struct CodexAccountIdentity: Equatable, Codable {
    let accountID: String
    let accountUserID: String?
    /// Not part of who the account is: a rotated token has a new expiry.
    var expiresAt: Date?

    init(accountID: String, accountUserID: String?, expiresAt: Date? = nil) {
        self.accountID = accountID
        self.accountUserID = accountUserID
        self.expiresAt = expiresAt
    }

    static func decode(accessToken: String) -> CodexAccountIdentity? {
        let parts = accessToken.split(separator: ".")
        guard parts.count >= 2 else { return nil }
        var payload = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        payload += String(repeating: "=", count: (4 - payload.count % 4) % 4)
        guard let data = Data(base64Encoded: payload),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let auth = claims["https://api.openai.com/auth"] as? [String: Any],
              let accountID = nonEmpty(auth["chatgpt_account_id"]) else {
            return nil
        }
        return CodexAccountIdentity(
            accountID: accountID,
            accountUserID: nonEmpty(auth["chatgpt_account_user_id"]),
            expiresAt: (claims["exp"] as? NSNumber).map { Date(timeIntervalSince1970: $0.doubleValue) }
        )
    }

    /// The same person in the same workspace. When either side has no
    /// per-person id, only the workspace can be compared.
    func isSameAccount(as other: CodexAccountIdentity) -> Bool {
        guard accountID == other.accountID else { return false }
        guard let mine = accountUserID, let theirs = other.accountUserID else { return true }
        return mine == theirs
    }

    private static func nonEmpty(_ value: Any?) -> String? {
        guard let string = value as? String else { return nil }
        let trimmed = string.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }
}








