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

    private let session: URLSession
    private let persistTokens: (KimiWebSessionTokens, ProviderAccountKey) async -> Bool
    /// The pair this client last renewed to, and the access token it
    /// replaced. A credential read before that renewal still carries the
    /// spent pair; presenting it again would fail, and the browser's copy of
    /// the session with it.
    private var renewals: [ProviderAccountKey: (replaced: String, tokens: KimiWebSessionTokens)] = [:]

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

    private func read(
        accessToken: String,
        monthly: Bool,
        fiveHour: Bool
    ) async -> (reading: KimiWebUsageReading, unauthorized: Bool, problems: [String]) {
        var reading = KimiWebUsageReading()
        var unauthorized = false
        var problems: [String] = []
        if monthly {
            let response = await fetchStats(accessToken: accessToken)
            switch response?.statusCode {
            case 200?:
                reading.monthly = KimiWebMembershipParser.monthlyUsage(from: response!.data)
                KimiLog.info(
                    "\(Self.webAPIBase) GetSubscriptionStats: HTTP 200, shape \(KimiLog.redactedShape(of: response!.data))"
                )
                if reading.monthly == nil {
                    problems.append("GetSubscriptionStats answered without a subscription balance")
                }
            case 401?:
                unauthorized = true
                KimiLog.info("\(Self.webAPIBase) GetSubscriptionStats: HTTP 401")
            case let status?:
                KimiLog.error("\(Self.webAPIBase) GetSubscriptionStats: HTTP \(status)")
                problems.append("GetSubscriptionStats returned HTTP \(status)")
            case nil:
                problems.append("GetSubscriptionStats did not answer")
            }
        }
        if fiveHour {
            let response = await fetchCodingUsages(accessToken: accessToken)
            switch response?.statusCode {
            case 200?:
                reading.fiveHour = KimiWebMembershipParser.fiveHourUsage(from: response!.data)
                KimiLog.info(
                    "\(Self.webAPIBase) GetUsages: HTTP 200, shape \(KimiLog.redactedShape(of: response!.data)), "
                    + "5H \(reading.fiveHour.map { "\($0.usedPercent)% resets \($0.resetDate.map { ISO8601DateFormatter().string(from: $0) } ?? "?")" } ?? "not found")"
                )
                if reading.fiveHour == nil {
                    problems.append("GetUsages answered without a FEATURE_CODING 5-hour window")
                }
            case 401?:
                unauthorized = true
                KimiLog.info("\(Self.webAPIBase) GetUsages: HTTP 401")
            case let status?:
                KimiLog.error("\(Self.webAPIBase) GetUsages: HTTP \(status)")
                problems.append("GetUsages returned HTTP \(status)")
            case nil:
                problems.append("GetUsages did not answer")
            }
        }
        return (reading, unauthorized, problems)
    }

    /// The kimi.ai account page's "5-hour usage" comes from Kimi's billing
    /// gateway, scoped to Kimi Code.
    private func fetchCodingUsages(accessToken: String) async -> (statusCode: Int, data: Data)? {
        guard let url = URL(
            string: "\(Self.webAPIBase)/kimi.gateway.billing.v1.BillingService/GetUsages"
        ) else { return nil }
        var request = baseRequest(url: url)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.httpBody = Data(#"{"scope":["FEATURE_CODING"]}"#.utf8)
        return await response(for: request)
    }

    private func fetchStats(accessToken: String) async -> (statusCode: Int, data: Data)? {
        guard let url = URL(
            string: "\(Self.webAPIBase)/kimi.gateway.membership.v2.MembershipService/GetSubscriptionStats"
        ) else { return nil }
        var request = baseRequest(url: url)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.httpBody = Data("{}".utf8)
        return await response(for: request)
    }

    private func refresh(tokens: KimiWebSessionTokens) async -> KimiWebSessionTokens? {
        guard let refreshToken = tokens.refreshToken,
              let url = URL(string: "https://auth.kimi.ai/api/account.gateway.v1.AuthService/RefreshToken"),
              let body = try? JSONSerialization.data(withJSONObject: ["refresh_token": refreshToken]) else {
            return nil
        }
        var request = baseRequest(url: url)
        request.httpBody = body
        let response = await response(for: request)
        KimiLog.info("kimi.ai RefreshToken: \(response.map { "HTTP \($0.statusCode)" } ?? "no answer")")
        guard let response, response.statusCode == 200 else {
            return nil
        }
        return KimiWebMembershipParser.refreshedTokens(
            from: response.data,
            previousRefreshToken: refreshToken
        )
    }

    private func baseRequest(url: URL) -> URLRequest {
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        // These requests identify the selected account with its bearer token.
        // A cookie left by another account must not override that identity.
        request.httpShouldHandleCookies = false
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        request.setValue("web", forHTTPHeaderField: "x-msh-platform")
        request.setValue("en-US", forHTTPHeaderField: "X-Language")
        request.setValue(
            "Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 Safari/537.36",
            forHTTPHeaderField: "User-Agent"
        )
        return request
    }

    private func response(for request: URLRequest) async -> (statusCode: Int, data: Data)? {
        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            KimiLog.error(
                "kimi.ai \(request.url?.host ?? "?")\(request.url?.path ?? ""): \(KimiLog.describe(error))"
            )
            return nil
        }
        guard let httpResponse = response as? HTTPURLResponse else {
            return nil
        }
        return (httpResponse.statusCode, data)
    }

    private func normalizedField(_ key: String, credentials: ProviderCredential) -> String? {
        guard let value = credentials.extraFields?[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }
        return value
    }
}

