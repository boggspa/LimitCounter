import Foundation

/// Reads local Gemini CLI history and metadata from the user's machine.
/// This is a no-API, user-controlled source that turns session files into
/// normalized usage snapshots.
///
/// Request Quotas (based on Gemini CLI documentation):
/// - OAuth Personal (Google account): 1,000 requests/day
/// - API Key (free tier): 250 requests/day (Flash model only)
/// - Vertex AI Express: varies by account

// MARK: - GeminiOAuthCredentials

/// Snapshot of `~/.gemini/oauth_creds.json` after parsing.
struct GeminiOAuthCredentials {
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


// MARK: - GeminiOAuthRefreshResponse

/// Decodes the response from Google's OAuth refresh endpoint.
struct GeminiOAuthRefreshResponse: Decodable {
    let accessToken: String
    let expiresIn: Int?
    let refreshToken: String?

    enum CodingKeys: String, CodingKey {
        case accessToken  = "access_token"
        case expiresIn    = "expires_in"
        case refreshToken = "refresh_token"
    }
}


// MARK: - GeminiQuotaBucket

/// One quota bucket returned by `retrieveUserQuota`.
struct GeminiQuotaBucket: Decodable {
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


// MARK: - GeminiQuotaResponse

struct GeminiQuotaResponse: Decodable {
    let buckets: [GeminiQuotaBucket]
}

