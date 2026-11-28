import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - CursorProviderClient (extension)

extension CursorProviderClient {
    /// Read the same three dashboard surfaces used by Cursor's Plan & Usage
    /// view. Billing dates and included-usage reset dates are distinct.
    /// These private Connect-RPC schemas come from the shipped Cursor client.
    func fetchModernCursorUsage(
        auth: AuthMaterial,
        localState: CursorLocalStateSnapshot?
    ) async throws -> QuotaSnapshot {
        async let usageData = fetchCursorDashboardData(method: "GetCurrentPeriodUsage", auth: auth)
        async let planData = try? fetchCursorDashboardData(method: "GetPlanInfo", auth: auth)
        async let botData = try? fetchCursorDashboardData(method: "GetSandUsageStatus", auth: auth)

        var usageError: Error?
        let usage: [String: Any]
        do {
            usage = try JSONSerialization.jsonObject(with: try await usageData) as? [String: Any] ?? [:]
        } catch {
            usage = [:]
            usageError = error
        }
        let plan = await planData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        let bot = await botData.flatMap { try? JSONSerialization.jsonObject(with: $0) as? [String: Any] }
        do {
            return try parseModernCursorUsage(json: usage, plan: plan, bot: bot, localState: localState)
        } catch {
            if let usageError, usage.isEmpty, plan == nil, bot == nil { throw usageError }
            throw error
        }
    }
    func fetchCursorDashboardData(method: String, auth: AuthMaterial) async throws -> Data {
        guard let url = URL(string: "https://api2.cursor.sh/aiserver.v1.DashboardService/\(method)") else {
            throw ProviderFetchError.networkError(underlying: URLError(.badURL))
        }
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "POST"
        switch auth {
        case .bearer(let accessToken):
            request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        case .cookie(let header):
            // The web cookie wraps the same bearer used by the editor's
            // Connect client: user-id::access-token (often URL encoded).
            let sessionCookie = header.split(separator: ";").compactMap { part -> String? in
                let pair = part.split(separator: "=", maxSplits: 1).map(String.init)
                guard pair.count == 2,
                      pair[0].trimmingCharacters(in: .whitespaces) == "WorkosCursorSessionToken" else { return nil }
                return pair[1].removingPercentEncoding ?? pair[1]
            }.first
            if let sessionCookie, let separator = sessionCookie.range(of: "::"),
               !sessionCookie[separator.upperBound...].isEmpty {
                request.setValue("Bearer \(sessionCookie[separator.upperBound...])", forHTTPHeaderField: "Authorization")
            } else {
                request.setValue(header, forHTTPHeaderField: "Cookie")
            }
            request.setValue("https://cursor.com", forHTTPHeaderField: "Origin")
            request.setValue("https://cursor.com/", forHTTPHeaderField: "Referer")
        case .localMetadataOnly:
            throw ProviderFetchError.notConfigured
        }
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue("1", forHTTPHeaderField: "Connect-Protocol-Version")
        request.httpBody = Data("{}".utf8)

        let (data, response) = try await session.data(for: request)
        guard let http = response as? HTTPURLResponse else {
            throw ProviderFetchError.networkError(underlying: URLError(.badServerResponse))
        }
        guard http.statusCode == 200 else {
            if http.statusCode == 401 || http.statusCode == 403 { throw ProviderFetchError.invalidCredential }
            if http.statusCode == 429 { throw ProviderFetchError.rateLimited }
            throw ProviderFetchError.parsingError("Cursor dashboard usage HTTP \(http.statusCode)")
        }
        return data
    }
    func getAuthMaterial(credentials: ProviderCredential?, localState: CursorLocalStateSnapshot?) async throws -> AuthMaterial {
        // Prefer an explicit web-session cookie imported from an in-app sign-in flow.
        if credentials?.extraFields?["cursorAuthMode"] == "cookie" {
            if let cookieHeader = credentials?.extraFields?["cursorCookieHeader"]?
                .trimmingCharacters(in: .whitespacesAndNewlines),
               !cookieHeader.isEmpty {
                return .cookie(cookieHeader)
            }

            if let cookieHeader = credentials?.normalizedAccessToken {
                return .cookie(cookieHeader)
            }
        }

        if let cookieHeader = credentials?.extraFields?["cursorCookieHeader"]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !cookieHeader.isEmpty {
            return .cookie(cookieHeader)
        }

        if credentials?.extraFields?["cursorAuthMode"] == "bearer",
           let token = credentials?.normalizedAccessToken,
           !token.isEmpty {
            return .bearer(token)
        }

        if let token = credentials?.normalizedAccessToken,
           !token.isEmpty,
           !shouldTreatCredentialTokenAsLocalMetadataOnly(token, credentials: credentials) {
            return .bearer(token)
        }

        if localState != nil {
            return .localMetadataOnly
        }

        throw ProviderFetchError.notConfigured
    }
}
