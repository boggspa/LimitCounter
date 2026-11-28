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

extension KimiWebMembershipClient {

    func read(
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
    func fetchCodingUsages(accessToken: String) async -> (statusCode: Int, data: Data)? {
        guard let url = URL(
            string: "\(Self.webAPIBase)/kimi.gateway.billing.v1.BillingService/GetUsages"
        ) else { return nil }
        var request = baseRequest(url: url)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.httpBody = Data(#"{"scope":["FEATURE_CODING"]}"#.utf8)
        return await response(for: request)
    }
    func fetchStats(accessToken: String) async -> (statusCode: Int, data: Data)? {
        guard let url = URL(
            string: "\(Self.webAPIBase)/kimi.gateway.membership.v2.MembershipService/GetSubscriptionStats"
        ) else { return nil }
        var request = baseRequest(url: url)
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.httpBody = Data("{}".utf8)
        return await response(for: request)
    }
    func refresh(tokens: KimiWebSessionTokens) async -> KimiWebSessionTokens? {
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
    func baseRequest(url: URL) -> URLRequest {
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
    func response(for request: URLRequest) async -> (statusCode: Int, data: Data)? {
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
    func normalizedField(_ key: String, credentials: ProviderCredential) -> String? {
        guard let value = credentials.extraFields?[key]?.trimmingCharacters(in: .whitespacesAndNewlines),
              !value.isEmpty else {
            return nil
        }
        return value
    }
}
