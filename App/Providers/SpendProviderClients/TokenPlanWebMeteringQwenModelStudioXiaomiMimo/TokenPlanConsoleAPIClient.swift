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

    /// Best-effort read of the banked reset count from the subscription
    /// record. The field is undocumented, so the payload is scanned for a key
    /// that pairs "reset" with a count-like word and holds a small integer;
    /// its top-level keys are logged so a renamed field is easy to spot.
    static func resetAvailableCount(
        _ config: TokenPlanConsoleAPI = .qwenPersonalSubscription,
        cookieHeader: String
    ) async throws -> Int? {
        guard let data = try await requestData(config, cookieHeader: cookieHeader) else { return nil }
        return parseResetAvailableCount(data)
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

    /// `insideResetObject` relaxes the key test for the children of an
    /// object that was itself named for resets (`resetInfo.availableTimes`).
    static func resetAvailableCount(
        in payload: [String: Any],
        depth: Int = 0,
        insideResetObject: Bool = false
    ) -> Int? {
        let countWords = ["count", "times", "remain", "avail", "num", "quantity", "left"]
        for key in payload.keys.sorted() {
            let lowered = key.lowercased()
            guard insideResetObject || lowered.contains("reset"),
                  countWords.contains(where: { lowered.contains($0) }),
                  let number = JSONValueParsing.numericValue(payload[key]),
                  number >= 0, number <= 50, number == number.rounded() else {
                continue
            }
            return Int(number)
        }
        guard depth < 2 else { return nil }
        for key in payload.keys.sorted() {
            if let nested = payload[key] as? [String: Any],
               let count = resetAvailableCount(
                   in: nested,
                   depth: depth + 1,
                   insideResetObject: insideResetObject || key.lowercased().contains("reset")
               ) {
                return count
            }
        }
        return nil
    }

    private static func requestData(
        _ config: TokenPlanConsoleAPI,
        cookieHeader: String
    ) async throws -> Data? {
        var components = URLComponents()
        components.scheme = "https"
        components.host = config.host
        components.path = "/cli/api.json"
        components.queryItems = [
            URLQueryItem(name: "action", value: config.action),
            URLQueryItem(name: "product", value: "sfm_bailian"),
            URLQueryItem(name: "api", value: config.api)
        ]
        guard let url = components.url else { return nil }

        let params: [String: Any] = [
            "Api": config.api,
            "V": "1.0",
            "Data": [
                "cornerstoneParam": [
                    "protocol": "V2",
                    "console": "ONE_CONSOLE",
                    "productCode": "p_efm",
                    "switchUserType": 3,
                    "consoleSite": "BAILIAN_ALIYUN"
                ]
            ]
        ]
        guard let paramsData = try? JSONSerialization.data(withJSONObject: params),
              let paramsJSON = String(data: paramsData, encoding: .utf8) else { return nil }

        var request = URLRequest(url: url)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("*/*", forHTTPHeaderField: "Accept")
        request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
        // The gateway is a different host from the console page that normally
        // calls it, so it sees these as cross-origin and expects both.
        request.setValue("https://modelstudio.console.alibabacloud.com", forHTTPHeaderField: "Origin")
        request.setValue(config.referer, forHTTPHeaderField: "Referer")
        request.httpBody = formEncodedBody(["params": paramsJSON, "region": config.region])

        // Cookie-inert: the console rotates session cookies, and the shared jar
        // would shadow the imported Keychain header on every later request.
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.httpCookieAcceptPolicy = .never
        configuration.httpCookieStorage = nil
        configuration.timeoutIntervalForRequest = 15
        let session = URLSession(configuration: configuration)
        defer { session.finishTasksAndInvalidate() }

        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else { return nil }
        guard (200...299).contains(http.statusCode) else {
            if http.statusCode == 401 || http.statusCode == 403 {
                throw ProviderFetchError.credentialExpired("Qwen console session expired. Reconnect the browser session.")
            }
            return nil
        }

        return data
    }

    static func parseUsage(_ data: Data) throws -> TokenPlanWebReading? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let envelope = root["data"] as? [String: Any] else { return nil }

        if let succeeded = envelope["success"] as? Bool, !succeeded {
            let code = (envelope["errorCode"] as? String) ?? ""
            // The gateway reports an expired console session in the body, not
            // the status code.
            if code.localizedCaseInsensitiveContains("NotLogined") {
                throw ProviderFetchError.credentialExpired("Qwen console session expired. Reconnect the browser session.")
            }
            throw ProviderFetchError.parsingError("Model Studio console API error\(code.isEmpty ? "" : ": \(code)")")
        }

        guard let dataV2 = envelope["DataV2"] as? [String: Any],
              let body = dataV2["data"] as? [String: Any],
              let payload = body["data"] as? [String: Any] else { return nil }

        // One response carries every period the plan has ever used, and the
        // console renders exactly one of them: the weekly pair when
        // `per1WeekPercentage` is a number, the monthly pair otherwise. Mirror
        // that rather than preferring whichever key is present, so a reset
        // timestamp left behind by an older plan shape cannot drag a monthly
        // account back onto the weekly meter — and so the app and the page
        // can never disagree about which figure is being shown.
        let weeklyFraction = JSONValueParsing.numericValue(payload["per1WeekPercentage"])
        let period: TokenPlanMeterPeriod = weeklyFraction != nil ? .weekly : .monthly
        let fraction = weeklyFraction ?? JSONValueParsing.numericValue(payload["per1MonthPercentage"])
        let resetMilliseconds = JSONValueParsing.numericValue(
            payload[period == .weekly ? "per1WeekResetTime" : "per1MonthResetTime"]
        )

        let usedPercent = fraction.map { min(max($0 * 100, 0), 100) }
        let periodEnd = resetMilliseconds.map { Date(timeIntervalSince1970: $0 / 1000) }

        guard usedPercent != nil || periodEnd != nil else { return nil }
        return TokenPlanWebReading(
            quotaUsedPercent: usedPercent,
            planName: nil,
            remainingDays: nil,
            periodEnd: periodEnd,
            meterPeriod: period
        )
    }

    /// Counts the banked resets the console's "{n} available" badge is drawn
    /// from. The badge is the length of the `result` array on `reset-card/list`
    /// — not a field on the subscription record — so a missing or renamed
    /// count there is expected rather than a parse failure.
    static func parseResetCardCount(_ data: Data) -> Int? {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let envelope = root["data"] as? [String: Any] else { return nil }
        if let succeeded = envelope["success"] as? Bool, !succeeded { return nil }
        guard let dataV2 = envelope["DataV2"] as? [String: Any],
              let body = dataV2["data"] as? [String: Any] else { return nil }
        let payload = (body["data"] as? [String: Any]) ?? body
        if let cards = payload["result"] as? [Any] { return cards.count }
        if let cards = body["result"] as? [Any] { return cards.count }
        if let cards = payload["result"] as? [String: Any], let total = JSONValueParsing.numericValue(cards["total"]) {
            return Int(total)
        }
        print("[TokenPlanConsoleAPI] reset-card payload keys: \(payload.keys.sorted())")
        return nil
    }

    private static func formEncodedBody(_ fields: [String: String]) -> Data {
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

