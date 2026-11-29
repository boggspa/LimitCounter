import Foundation

/// Reads local Gemini CLI history and metadata from the user's machine.
/// This is a no-API, user-controlled source that turns session files into
/// normalized usage snapshots.
///
/// Request Quotas (based on Gemini CLI documentation):
/// - OAuth Personal (Google account): 1,000 requests/day
/// - API Key (free tier): 250 requests/day (Flash model only)
/// - Vertex AI Express: varies by account

// MARK: - GeminiOAuthTokenManager

/// Coalesces concurrent token reads, refreshes the Google access token when
/// it's near expiry, and serves a usable bearer token to live-quota calls.
/// Tokens are persisted only in memory — the user's `~/.gemini/oauth_creds.json`
/// file is read-only for our purposes (Gemini CLI rewrites it when run).
actor GeminiOAuthTokenManager {
    static let shared = GeminiOAuthTokenManager()

    // Refresh slightly before the stored expiry so the live API call never
    // races a token going invalid mid-flight.
    private let refreshBuffer: TimeInterval = 5 * 60     // 5 min
    private let minRetryInterval: TimeInterval = 60      // post-failure backoff

    /// OAuth identifiers extracted verbatim from `chunk-B2OARGJJ.js` in the
    /// shipped Gemini CLI bundle (variables `OAUTH_CLIENT_ID` / `OAUTH_CLIENT_SECRET`).
    /// They are embedded in the public CLI binary; treating them as public
    /// "installed app" client identifiers is the standard Google pattern.
    private let clientID     = "681255809395-oo8ft2oprdrnp9e3aqf6av3hmdib135j.apps.googleusercontent.com"
    private let clientSecret = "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"

    /// In-memory override that survives the access-token expiry until the user
    /// next runs the Gemini CLI (which re-writes the file).
    private var refreshedAccessToken: String?
    private var refreshedExpiresAt: Date?
    private var inflight: Task<String?, Never>?
    private var lastFailureAt: Date?

    func currentAccessToken(geminiRootURL: URL) async -> String? {
        // Prefer our in-memory refreshed token if still valid.
        if let refreshedAccessToken,
           let refreshedExpiresAt,
           Date().addingTimeInterval(refreshBuffer) < refreshedExpiresAt {
            return refreshedAccessToken
        }

        guard let creds = Self.readOAuthCredsFile(geminiRootURL: geminiRootURL) else {
            return nil
        }

        if !creds.needsRefresh(buffer: refreshBuffer) {
            return creds.accessToken
        }

        // Refresh-error backoff.
        if let lastFailureAt, Date().timeIntervalSince(lastFailureAt) < minRetryInterval {
            return creds.accessToken
        }

        if let inflight {
            return await inflight.value
        }

        let task = Task { [creds] in
            await self.performRefresh(creds: creds)
        }
        inflight = task
        let result = await task.value
        inflight = nil

        if result == nil {
            lastFailureAt = Date()
            return creds.accessToken  // Stale but maybe still usable
        }
        lastFailureAt = nil
        return result
    }

    private func performRefresh(creds: GeminiOAuthCredentials) async -> String? {
        guard let refreshToken = creds.refreshToken, !refreshToken.isEmpty else {
            print("[GeminiOAuth] No refresh_token available — cannot refresh")
            return nil
        }

        let url = URL(string: "https://oauth2.googleapis.com/token")!
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")

        // Google's refresh request is x-www-form-urlencoded.
        let params = [
            "client_id":     clientID,
            "client_secret": clientSecret,
            "refresh_token": refreshToken,
            "grant_type":    "refresh_token"
        ]
        request.httpBody = params
            .map { "\($0.key)=\(Self.urlEncode($0.value))" }
            .joined(separator: "&")
            .data(using: .utf8)

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                let bodyStr = String(data: data, encoding: .utf8)?.prefix(300) ?? ""
                print("[GeminiOAuth] Refresh HTTP \(status): \(bodyStr)")
                return nil
            }
            let parsed = try JSONDecoder().decode(GeminiOAuthRefreshResponse.self, from: data)
            refreshedAccessToken = parsed.accessToken
            refreshedExpiresAt = parsed.expiresIn.map { Date().addingTimeInterval(TimeInterval($0)) }
            print("[GeminiOAuth] Refresh OK. New token expires in \(parsed.expiresIn ?? -1)s")
            return parsed.accessToken
        } catch {
            print("[GeminiOAuth] Refresh failed: \(error.localizedDescription)")
            return nil
        }
    }

    /// Reads and parses `oauth_creds.json` at `<geminiRootURL>/oauth_creds.json`.
    /// Caller must already hold security-scoped access on `geminiRootURL`.
    private static func readOAuthCredsFile(geminiRootURL: URL) -> GeminiOAuthCredentials? {
        let credsURL = geminiRootURL.appendingPathComponent("oauth_creds.json")
        guard let data = try? Data(contentsOf: credsURL),
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let accessToken = json["access_token"] as? String,
              !accessToken.isEmpty else {
            return nil
        }
        let refreshToken = json["refresh_token"] as? String
        let expiry = (json["expiry_date"] as? NSNumber)?.doubleValue
        return GeminiOAuthCredentials(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiryDateMillis: expiry
        )
    }

    private static func urlEncode(_ value: String) -> String {
        var allowed = CharacterSet.urlQueryAllowed
        allowed.remove(charactersIn: "&=+/?")
        return value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
    }
}

