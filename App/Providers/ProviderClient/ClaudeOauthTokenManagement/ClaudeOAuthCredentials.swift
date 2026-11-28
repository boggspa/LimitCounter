import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - ClaudeOAuthCredentials

/// Holds the parsed payload of Claude Code's keychain entry. We carry the raw
/// `claudeAiOauth` dictionary alongside the typed fields so the access-token
/// mirror can retain non-secret metadata (subscriptionType, rateLimitTier,
/// scopes, etc.).
nonisolated struct ClaudeOAuthCredentials {
    let accessToken: String
    let refreshToken: String?
    /// `expiresAt` from the keychain — milliseconds since the Unix epoch.
    let expiresAtMillis: Double?
    let scopes: [String]
    /// Full original `claudeAiOauth` dictionary for round-tripping.
    let rawOAuthDict: [String: Any]

    var expiresAt: Date? {
        guard let ms = expiresAtMillis else { return nil }
        return Date(timeIntervalSince1970: ms / 1000)
    }

    /// Returns true when the access token will expire within `buffer`.
    /// Treated as `false` when we have no expiry info (assume still valid; the
    /// API call itself will surface a 401 if it's actually dead).
    func needsRefresh(buffer: TimeInterval) -> Bool {
        guard let expiresAt else { return false }
        return Date().addingTimeInterval(buffer) >= expiresAt
    }

    /// The `claudeAiOauth` dictionary Limit Counter stores in its own keychain
    /// item.
    ///
    /// Every metadata key Claude Code wrote is carried through, but the
    /// refresh token is deliberately dropped. Claude Code owns renewal, so a
    /// second copy of the long-lived secret buys nothing — and leaving one
    /// around is what let an earlier build renew the shared lineage and write
    /// the result back into the CLI's keychain item.
    var mirrorPayload: [String: Any] {
        var dict = rawOAuthDict
        dict["accessToken"] = accessToken
        dict.removeValue(forKey: "refreshToken")
        if let expiresAtMillis {
            // Match Claude Code's storage format: integer milliseconds.
            dict["expiresAt"] = NSNumber(value: Int64(expiresAtMillis))
        }
        return dict
    }

    /// Builds the credential a refresh grant produced, keeping every metadata
    /// key Claude Code stored alongside the tokens (subscriptionType,
    /// rateLimitTier and anything a newer CLI adds) so the item we write back
    /// stays a drop-in replacement for the CLI's own.
    func applyingRefreshedTokens(
        accessToken: String,
        refreshToken: String?,
        expiresAt: Date,
        scopes: [String]?
    ) -> ClaudeOAuthCredentials {
        var raw = rawOAuthDict
        raw["accessToken"] = accessToken
        if let refreshToken {
            raw["refreshToken"] = refreshToken
        }
        let millis = expiresAt.timeIntervalSince1970 * 1000
        raw["expiresAt"] = NSNumber(value: Int64(millis))
        let resolvedScopes = (scopes?.isEmpty == false) ? scopes! : self.scopes
        if !resolvedScopes.isEmpty {
            raw["scopes"] = resolvedScopes
        }
        return ClaudeOAuthCredentials(
            accessToken: accessToken,
            refreshToken: refreshToken ?? self.refreshToken,
            expiresAtMillis: millis,
            scopes: resolvedScopes,
            rawOAuthDict: raw
        )
    }
}

