import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif

// MARK: - Claude OAuth Response

struct ClaudeOAuthWindow: Decodable {
    let utilization: Double?
    let resetAt: Date?

    enum CodingKeys: String, CodingKey {
        case utilization
        case resetAt = "resets_at"
    }
}

enum ClaudeOAuthModelWindowMapper {
    static func quotaWindow(
        label: String,
        subtitle: String,
        from window: ClaudeOAuthWindow?
    ) -> QuotaWindow? {
        guard let window, let utilization = window.utilization else {
            return nil
        }

        return QuotaWindow(
            label: label,
            windowKind: .weekly,
            used: utilization,
            total: 100,
            resetDate: window.resetAt,
            unit: "%",
            subtitle: subtitle
        )
    }

    static func fableQuotaWindow(from window: ClaudeOAuthWindow?) -> QuotaWindow? {
        quotaWindow(
            label: "🪐 Fable",
            subtitle: fableSubtitle(for: window?.utilization),
            from: window
        )
    }

    private static func fableSubtitle(for utilization: Double?) -> String {
        guard let utilization, utilization <= 0 else {
            return "Fable 7-day rolling window"
        }
        return "You haven't used Fable yet"
    }
}

struct ClaudeOAuthLimit: Decodable {
    let group: String?
    let kind: String?
    let percent: Double?
    let resetAt: Date?
    let scope: String?

    enum CodingKeys: String, CodingKey {
        case group
        case kind
        case percent
        case resetAt = "resets_at"
        case scope
    }

    init(group: String?, kind: String?, percent: Double?, resetAt: Date?, scope: String?) {
        self.group = group
        self.kind = kind
        self.percent = percent
        self.resetAt = resetAt
        self.scope = scope
    }

    init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        group = try container.decodeIfPresent(String.self, forKey: .group)
        kind = try container.decodeIfPresent(String.self, forKey: .kind)
        percent = try container.decodeIfPresent(Double.self, forKey: .percent)
        resetAt = try container.decodeIfPresent(Date.self, forKey: .resetAt)
        scope = try? container.decodeIfPresent(String.self, forKey: .scope)
    }

    var isFableWeeklyLimit: Bool {
        let normalizedGroup = group?.lowercased()
        let normalizedKind = kind?.lowercased()
        let normalizedScope = scope?.lowercased()

        return normalizedGroup == "weekly"
            && (
                normalizedKind == "weekly_scoped"
                    || normalizedKind?.contains("fable") == true
                    || normalizedScope?.contains("fable") == true
            )
    }

    var oauthWindow: ClaudeOAuthWindow? {
        guard let percent else { return nil }
        return ClaudeOAuthWindow(utilization: percent, resetAt: resetAt)
    }
}

struct ClaudeOAuthExtraUsage: Decodable {
    let isEnabled: Bool
    let monthlyLimit: Double?
    let usedCredits: Double?
    let utilization: Double?
    let currency: String?

    enum CodingKeys: String, CodingKey {
        case isEnabled = "is_enabled"
        case monthlyLimit = "monthly_limit"
        case usedCredits = "used_credits"
        case utilization
        case currency
    }
}

struct ClaudePrepaidCreditsResponse: Decodable {
    let amount: Double
    let currency: String
}

nonisolated enum ClaudeUsageCreditMapper {
    /// Claude Code's OAuth schema reports money in currency minor units.
    private static func currencyAmount(_ minorUnits: Double, currency: String) -> (Double, String)? {
        let code = currency.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
        guard minorUnits.isFinite, minorUnits >= 0,
              Locale.commonISOCurrencyCodes.contains(code) else { return nil }
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.numberStyle = .currency
        formatter.currencyCode = code
        return (minorUnits / pow(10, Double(formatter.maximumFractionDigits)), code)
    }

    static func prepaidBalance(from response: ClaudePrepaidCreditsResponse) -> QuotaBalance? {
        guard let (amount, currency) = currencyAmount(response.amount, currency: response.currency) else { return nil }
        return QuotaBalance(label: "Usage Credits", amount: amount, unit: currency,
                            subtitle: "Remaining purchased credits reported by Claude")
    }

    static func extraUsageBalances(from extra: ClaudeOAuthExtraUsage?) -> [QuotaBalance] {
        guard let extra, extra.isEnabled, let used = extra.usedCredits,
              let (usedAmount, currency) = currencyAmount(used, currency: extra.currency ?? "USD") else { return [] }
        if let limit = extra.monthlyLimit,
           let (limitAmount, _) = currencyAmount(limit, currency: currency) {
            return [QuotaBalance(label: "Extra usage limit remaining", amount: max(0, limitAmount - usedAmount),
                                 unit: currency,
                                 subtitle: "\(usedAmount.compactString) of \(limitAmount.compactString) \(currency) used this month; purchased balance is separate")]
        }
        return [QuotaBalance(label: "Extra usage used", amount: usedAmount, unit: currency,
                             subtitle: "Additional usage this month; purchased balance is separate")]
    }
}

/// Mirrors Claude Code's read-only prepaid balance request, using the same OAuth account.
/// Failure is supplemental: it must never erase successfully fetched quota windows.
struct ClaudePrepaidCreditsClient {
    let session: URLSession

    init(session: URLSession = .shared) { self.session = session }

    static func request(token: String, organizationID: String?) -> URLRequest? {
        guard let organizationID, UUID(uuidString: organizationID) != nil,
              let url = URL(string: "https://api.anthropic.com/api/oauth/organizations/\(organizationID)/prepaid/credits") else { return nil }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 3)
        request.httpMethod = "GET"
        request.httpShouldHandleCookies = false
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("2023-06-01", forHTTPHeaderField: "anthropic-version")
        request.setValue(organizationID, forHTTPHeaderField: "x-organization-uuid")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        return request
    }

    func fetchBalance(token: String, organizationID: String?) async -> QuotaBalance? {
        guard let request = Self.request(token: token, organizationID: organizationID) else { return nil }
        do {
            let (data, response) = try await session.data(for: request, delegate: ClaudePrepaidRedirectPolicy())
            guard let http = response as? HTTPURLResponse, http.statusCode == 200,
                  data.count <= 1_048_576,
                  let balance = try? JSONDecoder().decode(ClaudePrepaidCreditsResponse.self, from: data) else { return nil }
            return ClaudeUsageCreditMapper.prepaidBalance(from: balance)
        } catch {
            return nil
        }
    }
}

final class ClaudePrepaidRedirectPolicy: NSObject, URLSessionTaskDelegate {
    func urlSession(_ session: URLSession, task: URLSessionTask,
                    willPerformHTTPRedirection response: HTTPURLResponse,
                    newRequest request: URLRequest, completionHandler: @escaping (URLRequest?) -> Void) {
        completionHandler(nil)
    }
}

