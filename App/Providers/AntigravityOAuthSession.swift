import Foundation




// MARK: - AntigravityOAuthSession

struct AntigravityOAuthSession: Equatable {
    let accessToken: String
    let refreshToken: String?
    let expiry: Date?
}

