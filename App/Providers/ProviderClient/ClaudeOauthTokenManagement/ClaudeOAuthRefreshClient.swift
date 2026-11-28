import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif

// MARK: - Claude OAuth Token Management

/// Resolved Claude subscription tier, preferably derived from the live OAuth
/// profile and backed by the mirrored keychain metadata when profile lookup
/// is unavailable.
// MARK: - ClaudeOAuthRefreshClient

/// The refresh grant Claude Code uses, kept here but **deliberately not wired
/// up**.
///
/// Limit Counter used to renew the credential itself so the meters survived
/// stretches where the CLI never ran. That shared one refresh-token lineage
/// between two processes, and handing the result back to Claude Code meant
/// writing the CLI's keychain item — which reset its keychain grant and left
/// the CLI asking for the login password on every read. Renewal now belongs
/// to the CLI alone; `ClaudeOAuthTokenManager` only reads.
///
/// What remains is the endpoint, client id and scope set, which were
/// expensive to establish and are covered by tests. Nothing in the app calls
/// `refresh(_:)`, and nothing should without solving the lineage problem
/// first.
nonisolated enum ClaudeOAuthRefreshClient {
    /// Claude Code's public OAuth client id. Reusing it would keep anything we
    /// mint interchangeable with the CLI's own credential.
    static let clientID = "9d1c250a-e61b-44d9-88ed-5944d1962f5e"
    static let tokenEndpoint = URL(string: "https://platform.claude.com/v1/oauth/token")!

    /// The scope set Claude Code signs in with. `user:profile` is the one
    /// `/api/oauth/usage` requires — a token minted without it (as
    /// `claude setup-token` does, which is inference-only) cannot read the
    /// quota meters at all.
    static let scopes = [
        "user:profile",
        "user:inference",
        "user:sessions:claude_code",
        "user:mcp_servers",
        "user:file_upload"
    ]

    enum RefreshError: Error, CustomStringConvertible {
        case noRefreshToken
        case rejected(status: Int)
        case malformedResponse
        case transport(Error)

        var description: String {
            switch self {
            case .noRefreshToken:      return "no refresh token stored"
            case .rejected(let status): return "token endpoint returned HTTP \(status)"
            case .malformedResponse:   return "token endpoint returned an unparseable body"
            case .transport(let error): return "network error: \(error.localizedDescription)"
            }
        }

        /// A rejected refresh token is terminal — retrying cannot fix it, and
        /// the user has to sign in again in Claude Code.
        var isTerminal: Bool {
            switch self {
            case .noRefreshToken: return true
            case .rejected(let status): return status == 400 || status == 401 || status == 403
            case .malformedResponse, .transport: return false
            }
        }

        /// How long to wait before trying again. The token endpoint rate-limits
        /// without sending `Retry-After`, so a 429 gets its own longer pause
        /// rather than the generic transient one.
        var retryDelay: TimeInterval {
            switch self {
            case .rejected(let status) where status == 429: return 15 * 60
            default: return 5 * 60
            }
        }
    }

    static func refresh(_ credentials: ClaudeOAuthCredentials) async throws -> ClaudeOAuthCredentials {
        let request = try refreshRequest(for: credentials)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await URLSession.shared.data(for: request)
        } catch {
            throw RefreshError.transport(error)
        }

        return try Self.credentials(
            fromRefreshResponse: data,
            status: (response as? HTTPURLResponse)?.statusCode ?? 0,
            base: credentials
        )
    }

    static func refreshRequest(for credentials: ClaudeOAuthCredentials) throws -> URLRequest {
        guard let refreshToken = credentials.refreshToken, !refreshToken.isEmpty else {
            throw RefreshError.noRefreshToken
        }

        var request = URLRequest(url: tokenEndpoint, timeoutInterval: 30)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.httpBody = try JSONSerialization.data(withJSONObject: [
            "grant_type": "refresh_token",
            "refresh_token": refreshToken,
            "client_id": clientID,
            "scope": scopes.joined(separator: " ")
        ])
        return request
    }

    static func credentials(
        fromRefreshResponse data: Data,
        status: Int,
        base: ClaudeOAuthCredentials,
        now: Date = Date()
    ) throws -> ClaudeOAuthCredentials {
        guard status == 200 else {
            throw RefreshError.rejected(status: status)
        }
        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessToken = json["access_token"] as? String,
              !accessToken.isEmpty,
              let expiresIn = (json["expires_in"] as? NSNumber)?.doubleValue else {
            throw RefreshError.malformedResponse
        }

        // The endpoint omits `refresh_token` when it does not rotate; keeping
        // the existing one then leaves both stores valid.
        let rotated = json["refresh_token"] as? String
        let grantedScopes = (json["scope"] as? String)?
            .split(separator: " ")
            .map(String.init)

        return base.applyingRefreshedTokens(
            accessToken: accessToken,
            refreshToken: rotated ?? base.refreshToken,
            expiresAt: now.addingTimeInterval(expiresIn),
            scopes: grantedScopes
        )
    }
}




