import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - KimiWebMembershipClient

actor KimiWebMembershipClient {
    /// kimi.ai's Connect gateway, which the account pages call.
    static let webAPIBase = "https://www.kimi.ai/apiv2"

    let session: URLSession
    let persistTokens: (KimiWebSessionTokens, ProviderAccountKey) async -> Bool
    /// The pair this client last renewed to, and the access token it
    /// replaced. A credential read before that renewal still carries the
    /// spent pair; presenting it again would fail, and the browser's copy of
    /// the session with it.
    var renewals: [ProviderAccountKey: (replaced: String, tokens: KimiWebSessionTokens)] = [:]

    init(
        session: URLSession = .shared,
        persistTokens: ((KimiWebSessionTokens) async -> Bool)? = nil,
        persistAccountTokens: @escaping (KimiWebSessionTokens, ProviderAccountKey) async -> Bool = {
            await KimiWebCredentialStore.shared.persist($0, for: $1)
        }
    ) {
        self.session = session
        if let persistTokens {
            self.persistTokens = { tokens, _ in await persistTokens(tokens) }
        } else {
            self.persistTokens = persistAccountTokens
        }
    }

    /// Whether a kimi.ai web session is stored with this credential.
    nonisolated static func hasWebSession(_ credentials: ProviderCredential) -> Bool {
        guard let value = credentials.extraFields?["kimiWebAccessToken"]?
            .trimmingCharacters(in: .whitespacesAndNewlines) else {
            return false
        }
        return !value.isEmpty
    }

    func fetchMonthlyUsage(credentials: ProviderCredential) async throws -> KimiWebMonthlyUsageReading? {
        try await fetchUsage(credentials: credentials, monthly: true, fiveHour: false)?.monthly
    }

    /// Reads the asked-for windows with one access token, renewing it at most
    /// once for all of them: the refresh token rotates on use, so the two
    /// requests share one renewal rather than each spending its own.
    func fetchUsage(
        credentials: ProviderCredential,
        monthly: Bool,
        fiveHour: Bool
    ) async throws -> KimiWebUsageReading? {
        try await fetchUsageReport(credentials: credentials, monthly: monthly, fiveHour: fiveHour).reading
    }

    /// `fetchUsage`, plus why an asked-for half is missing, in words the
    /// card can show. Throws only when rotated tokens could not be saved.
    func fetchUsageReport(
        credentials: ProviderCredential,
        account: ProviderAccountKey = .primary(.kimi),
        monthly: Bool,
        fiveHour: Bool
    ) async throws -> KimiWebSessionOutcome {
        guard monthly || fiveHour else { return KimiWebSessionOutcome() }
        guard let accessToken = normalizedField("kimiWebAccessToken", credentials: credentials) else {
            return KimiWebSessionOutcome(failure: "no web session stored")
        }
        let refreshToken = normalizedField("kimiWebRefreshToken", credentials: credentials)
        var tokens = KimiWebSessionTokens(accessToken: accessToken, refreshToken: refreshToken)
        if let renewal = renewals[account], renewal.replaced == accessToken {
            tokens = renewal.tokens
        }

        var pass = await read(accessToken: tokens.accessToken, monthly: monthly, fiveHour: fiveHour)
        var renewalProblem: String?
        if pass.unauthorized {
            if let refreshed = await refresh(tokens: tokens) {
                tokens = refreshed
                guard await persistTokens(tokens, account) else {
                    KimiLog.error("kimi.ai web session: renewed, but the rotated tokens could not be saved to Keychain")
                    throw ProviderFetchError.credentialExpired(
                        "Kimi refreshed the browser session, but Limit Counter could not save the rotated tokens. Unlock Keychain and import the Kimi browser session again."
                    )
                }
                renewals[account] = (replaced: accessToken, tokens: refreshed)
                KimiLog.info("kimi.ai web session: renewed and saved the rotated tokens")
                pass = await read(accessToken: tokens.accessToken, monthly: monthly, fiveHour: fiveHour)
                if pass.unauthorized {
                    renewalProblem = "kimi.ai still answered 401 after renewing the session"
                }
            } else {
                renewalProblem = tokens.refreshToken == nil
                    ? "the session expired and has no refresh token; import the Kimi web session again"
                    : "the session expired and kimi.ai refused to renew it; import the Kimi web session again"
            }
        }
        var reading: KimiWebUsageReading? = pass.reading
        if reading?.monthly == nil, reading?.fiveHour == nil {
            reading = nil
        }
        let problems = ([renewalProblem] + pass.problems.map(Optional.some)).compactMap { $0 }
        let failure = problems.isEmpty ? nil : problems.joined(separator: "; ")
        if let failure {
            KimiLog.error("kimi.ai web session: \(failure)")
        }
        return KimiWebSessionOutcome(reading: reading, failure: failure)
    }







}

