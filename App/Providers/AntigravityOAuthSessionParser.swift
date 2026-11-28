import Foundation





// MARK: - AntigravityOAuthSessionParser

nonisolated enum AntigravityOAuthSessionParser {
    private struct Envelope: Decodable {
        let token: Token
    }

    private struct Token: Decodable {
        let accessToken: String
        let refreshToken: String?
        let expiry: String?

        private enum CodingKeys: String, CodingKey {
            case accessToken = "access_token"
            case refreshToken = "refresh_token"
            case expiry
        }
    }

    static func parse(_ data: Data) throws -> AntigravityOAuthSession {
        let envelope = try JSONDecoder().decode(Envelope.self, from: data)
        let accessToken = envelope.token.accessToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !accessToken.isEmpty else { throw ProviderFetchError.invalidCredential }

        let refreshToken = envelope.token.refreshToken?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty

        return AntigravityOAuthSession(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiry: envelope.token.expiry.flatMap(parseDate)
        )
    }

    private static func parseDate(_ value: String) -> Date? {
        let fractional = ISO8601DateFormatter()
        fractional.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return fractional.date(from: value) ?? ISO8601DateFormatter().date(from: value)
    }
}

