import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - TokenPlanConsoleAPIClient

/// Reads the Token Plan quota as data instead of scraping the rendered console.
///
/// The console draws its quota meter from this API, and the same session cookie
/// the app already imports authenticates it. Scraping the page for the same
/// number was fragile in a way that could not be fixed by better patterns: the
/// value's position relative to the progress bar's "0% / 100%" axis labels is
/// not stable in flat `innerText`, and the readiness poll driving the refresh
/// would accept an axis label the moment it painted — reporting a confident 0%
/// against a page showing 100%. This returns the figure the console itself uses.
enum TokenPlanConsoleAPIClient {
    /// The `*Percentage` fields are 0-1 fractions, not percentages: the console
    /// renders them as `percentage * 100`, and this account read `1.0` while the
    /// page displayed 100%. The `*ResetTime` fields are epoch milliseconds.
    /// Standard plans report the `per1Month*` pair; older weekly plans report
    /// `per1Week*`. Both live on the same response.
    static func usageReading(
        _ config: TokenPlanConsoleAPI = .qwenPersonalUsage,
        cookieHeader: String
    ) async throws -> TokenPlanWebReading? {
        guard let data = try await requestData(config, cookieHeader: cookieHeader) else { return nil }
        return try parseUsage(data)
    }


    /// Counts the banked resets from the console's own reset-card list, which
    /// is where its "{n} available" badge actually comes from.
    static func resetCardCount(
        _ config: TokenPlanConsoleAPI = .qwenPersonalResetCards,
        cookieHeader: String
    ) async throws -> Int? {
        guard let data = try await requestData(config, cookieHeader: cookieHeader) else { return nil }
        return parseResetCardCount(data)
    }

    static func parseResetAvailableCount(_ data: Data) -> Int? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let envelope = root["data"] as? [String: Any] else { return nil }
        if let succeeded = envelope["success"] as? Bool, !succeeded { return nil }
        guard let dataV2 = envelope["DataV2"] as? [String: Any],
              let body = dataV2["data"] as? [String: Any] else { return nil }
        let payload = (body["data"] as? [String: Any]) ?? body
        print("[TokenPlanConsoleAPI] subscription payload keys: \(payload.keys.sorted())")
        return resetAvailableCount(in: payload)
    }





    static func formEncodedBody(_ fields: [String: String]) -> Data {
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let encoded = fields
            .map { key, value in
                let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
                let v = value.addingPercentEncoding(withAllowedCharacters: allowed) ?? value
                return "\(k)=\(v)"
            }
            .sorted()
            .joined(separator: "&")
        return Data(encoded.utf8)
    }
}

