import Foundation

/// Reads local Gemini CLI history and metadata from the user's machine.
/// This is a no-API, user-controlled source that turns session files into
/// normalized usage snapshots.
///
/// Request Quotas (based on Gemini CLI documentation):
/// - OAuth Personal (Google account): 1,000 requests/day
/// - API Key (free tier): 250 requests/day (Flash model only)
/// - Vertex AI Express: varies by account
// MARK: - Gemini Code Assist Live Quota
//
// Replaces the prior heuristic (counting local history files) with the same
// authoritative source that `gemini /model` shows in the terminal: Google's
// internal Code Assist endpoint, called by the CLI as `retrieveUserQuota`.
// The response includes one bucket per model with a real `remainingFraction`.
//
// Endpoint:  POST https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuota
// Body:      {"project": "default"}
// Auth:      Authorization: Bearer <google_oauth_access_token>
// Identifiers and refresh endpoint extracted from the shipped Gemini CLI bundle.

/// Snapshot of `~/.gemini/oauth_creds.json` after parsing.
private struct GeminiOAuthCredentials {
    let accessToken: String
    let refreshToken: String?
    let expiryDateMillis: Double?  // ms since epoch (Google's format)

    var expiresAt: Date? {
        expiryDateMillis.map { Date(timeIntervalSince1970: $0 / 1000) }
    }

    func needsRefresh(buffer: TimeInterval) -> Bool {
        guard let expiresAt else { return false }
        return Date().addingTimeInterval(buffer) >= expiresAt
    }
}

/// Decodes the response from Google's OAuth refresh endpoint.
private struct GeminiOAuthRefreshResponse: Decodable {
    let accessToken: String
    let expiresIn: Int?
    let refreshToken: String?

    enum CodingKeys: String, CodingKey {
        case accessToken  = "access_token"
        case expiresIn    = "expires_in"
        case refreshToken = "refresh_token"
    }
}

/// One quota bucket returned by `retrieveUserQuota`.
private struct GeminiQuotaBucket: Decodable {
    let modelId: String
    let remainingFraction: Double?
    let remainingAmount: String?
    let resetTime: Date?
    let tokenType: String?

    enum CodingKeys: String, CodingKey {
        case modelId          = "modelId"
        case remainingFraction = "remainingFraction"
        case remainingAmount  = "remainingAmount"
        case resetTime        = "resetTime"
        case tokenType        = "tokenType"
    }
}

private struct GeminiQuotaResponse: Decodable {
    let buckets: [GeminiQuotaBucket]
}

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

/// Per-cycle cache for the live quota response so we don't hammer Google's
/// endpoint at the dashboard's refresh interval. 90s fresh, 30 min stale fallback.
private final class GeminiQuotaCache: @unchecked Sendable {
    static let shared = GeminiQuotaCache()
    private let freshTTL: TimeInterval = 90
    private let staleTTL: TimeInterval = 30 * 60
    private let lock = NSLock()
    private var stored: (windows: [QuotaWindow], fetchedAt: Date)?

    func fresh() -> [QuotaWindow]? {
        lock.lock(); defer { lock.unlock() }
        guard let stored, Date().timeIntervalSince(stored.fetchedAt) < freshTTL else { return nil }
        return stored.windows
    }
    func staleFallback() -> [QuotaWindow]? {
        lock.lock(); defer { lock.unlock() }
        guard let stored, Date().timeIntervalSince(stored.fetchedAt) < staleTTL else { return nil }
        return stored.windows
    }
    func store(_ windows: [QuotaWindow]) {
        lock.lock(); defer { lock.unlock() }
        stored = (windows, Date())
    }
}

enum GeminiLiveQuotaFetcher {
    /// Calls the Code Assist quota endpoint and returns one `QuotaWindow` per
    /// bucket. Returns nil on auth/network failure (caller falls back to the
    /// local heuristic).
    static func fetchWindows(accessToken: String) async -> [QuotaWindow]? {
        if let cached = GeminiQuotaCache.shared.fresh() {
            return cached
        }
        let url = URL(string: "https://cloudcode-pa.googleapis.com/v1internal:retrieveUserQuota")!
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.httpBody = try? JSONSerialization.data(withJSONObject: ["project": "default"])

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                let status = (response as? HTTPURLResponse)?.statusCode ?? -1
                print("[GeminiLiveQuota] HTTP \(status) — falling back to stale cache if any")
                return GeminiQuotaCache.shared.staleFallback()
            }
            let decoder = JSONDecoder()
            decoder.dateDecodingStrategy = ISO8601Timestamp.decodingStrategy
            let parsed = try decoder.decode(GeminiQuotaResponse.self, from: data)

            let windows = buildWindows(from: parsed.buckets)
            GeminiQuotaCache.shared.store(windows)
            return windows
        } catch {
            print("[GeminiLiveQuota] Fetch error: \(error.localizedDescription)")
            return GeminiQuotaCache.shared.staleFallback()
        }
    }

    /// Maps each bucket into a `QuotaWindow`. Order matches what Gemini CLI
    /// shows: current-generation Pro / Flash / Flash Lite first, previews last;
    /// most-used at the top of each tier.
    private static func buildWindows(from buckets: [GeminiQuotaBucket]) -> [QuotaWindow] {
        // Sort: highest "used" first within priority tiers.
        let sorted = buckets.sorted { a, b in
            let aUsed = 1.0 - (a.remainingFraction ?? 1.0)
            let bUsed = 1.0 - (b.remainingFraction ?? 1.0)
            if (priority(a.modelId) != priority(b.modelId)) {
                return priority(a.modelId) < priority(b.modelId)
            }
            return aUsed > bUsed
        }

        return sorted.compactMap { bucket -> QuotaWindow? in
            guard let remaining = bucket.remainingFraction else { return nil }
            let usedPercent = max(0.0, min(100.0, (1.0 - remaining) * 100.0))
            return QuotaWindow(
                label: displayName(for: bucket.modelId),
                windowKind: .daily,
                used: usedPercent,
                total: 100,
                resetDate: bucket.resetTime,
                unit: "%",
                subtitle: "Live from Code Assist: \(bucket.modelId)"
            )
        }
    }

    /// Lower number = shown earlier. Groups by family then generation.
    private static func priority(_ modelId: String) -> Int {
        let id = modelId.lowercased()
        // Newest generation first.
        let genWeight = id.contains("3.1") ? 0 :
                        id.contains("3-") || id.hasSuffix("-3") ? 10 :
                        id.contains("2.5") ? 20 : 30
        let famWeight = id.contains("flash-lite") ? 2 :
                        id.contains("flash")      ? 1 :
                        id.contains("pro")        ? 0 : 3
        return genWeight + famWeight
    }

    /// Friendly label like "Pro 3.1 (preview)" or "Flash 2.5".
    private static func displayName(for modelId: String) -> String {
        let id = modelId.lowercased()
        let family: String =
            id.contains("flash-lite") ? "Flash Lite" :
            id.contains("flash")      ? "Flash" :
            id.contains("pro")        ? "Pro" : modelId
        let generation: String =
            id.contains("3.1") ? "3.1" :
            id.contains("3-")  || id.hasSuffix("-3") ? "3" :
            id.contains("2.5") ? "2.5" : ""
        let isPreview = id.contains("preview")
        let parts = [family, generation].filter { !$0.isEmpty }
        let base = parts.joined(separator: " ")
        return isPreview ? "\(base) (preview)" : base
    }
}
