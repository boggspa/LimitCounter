import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif



// MARK: - KimiProviderClient (extension)

extension KimiProviderClient {
    static func webReport(
        _ client: KimiWebMembershipClient,
        credentials: ProviderCredential,
        account: ProviderAccountKey,
        monthly: Bool,
        fiveHour: Bool
    ) async -> KimiWebSessionOutcome {
        do {
            return try await client.fetchUsageReport(
                credentials: credentials,
                account: account,
                monthly: monthly,
                fiveHour: fiveHour
            )
        } catch {
            return KimiWebSessionOutcome(failure: KimiLog.describe(error))
        }
    }
    /// Kimi Code's own reading: the CLI sign-in or Console key, `/usages`
    /// and `/me`. Throws on any fault; `fetchSnapshot` decides what that
    /// means for the card.
    func fetchCodeSnapshot(credentials: ProviderCredential) async throws -> QuotaSnapshot {
        let authorization: KimiAuthorization
        do {
            authorization = try await resolvedAuthorization(from: credentials)
        } catch {
            KimiLog.error("Kimi Code sign-in: \(KimiLog.describe(error))")
            throw error
        }
        let accessToken = authorization.accessToken
        guard !accessToken.isEmpty else { throw ProviderFetchError.notConfigured }

        let usageURL = try resolvedUsageURL(from: credentials, environment: authorization.environment)
        // The usage payload stopped naming the plan; `/me` beside it does.
        async let planName = fetchPlanName(
            from: usageURL.deletingLastPathComponent().appendingPathComponent("me"),
            accessToken: accessToken
        )
        var request = URLRequest(url: usageURL)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        request.setValue("no-cache", forHTTPHeaderField: "Pragma")

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            KimiLog.error("Kimi Code usages \(usageURL.host ?? "?"): \(KimiLog.describe(error))")
            throw ProviderFetchError.networkError(underlying: error)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw ProviderFetchError.unknown
        }
        KimiLog.info("Kimi Code usages \(usageURL.host ?? "?")\(usageURL.path): HTTP \(httpResponse.statusCode)")

        switch httpResponse.statusCode {
        case 200..<300:
            return try KimiUsageNormalizer.snapshot(
                from: data,
                fetchedAt: Date(),
                planName: await planName
            )
        case 401, 403:
            throw ProviderFetchError.invalidCredential
        case 429:
            throw ProviderFetchError.rateLimited
        default:
            throw ProviderFetchError.parsingError("Kimi usage endpoint returned HTTP \(httpResponse.statusCode).")
        }
    }
    /// Replaces Kimi Code's 5H window with the web session's, in the same
    /// place and shape, so snapshot readers see only the numbers change.
    static func mergeFiveHourUsage(
        _ reading: KimiWebFiveHourUsageReading?,
        into snapshot: QuotaSnapshot
    ) -> QuotaSnapshot {
        guard let reading else { return snapshot }
        let fiveHourWindow = QuotaWindow(
            label: "5H",
            windowKind: .sliding,
            used: reading.usedPercent,
            total: 100,
            resetDate: reading.resetDate,
            unit: "%",
            subtitle: "Rolling 5h quota"
        )
        var windows = snapshot.windows
        if let index = windows.firstIndex(where: {
            $0.windowKind == .sliding || $0.label.caseInsensitiveCompare("5H") == .orderedSame
        }) {
            windows[index] = fiveHourWindow
        } else {
            windows.insert(fiveHourWindow, at: 0)
        }
        return QuotaSnapshot(
            id: snapshot.id,
            providerID: snapshot.providerID,
            displayName: snapshot.displayName,
            planName: snapshot.planName,
            windows: windows,
            stats: snapshot.stats,
            balances: snapshot.balances,
            signals: snapshot.signals,
            events: snapshot.events,
            fetchState: snapshot.fetchState,
            fetchedAt: snapshot.fetchedAt
        )
    }
    static func mergeMonthlyUsage(
        _ reading: KimiWebMonthlyUsageReading?,
        into snapshot: QuotaSnapshot
    ) -> QuotaSnapshot {
        guard let reading else { return snapshot }
        let monthlyWindow = QuotaWindow(
            label: "Monthly",
            windowKind: .monthly,
            used: reading.usedPercent,
            total: 100,
            resetDate: reading.resetDate,
            unit: "%",
            subtitle: "Shared Kimi membership credits"
        )
        let windows = snapshot.windows.filter {
            $0.windowKind != .monthly && $0.label.caseInsensitiveCompare("Monthly") != .orderedSame
        } + [monthlyWindow]
        return QuotaSnapshot(
            id: snapshot.id,
            providerID: snapshot.providerID,
            displayName: snapshot.displayName,
            planName: snapshot.planName,
            windows: windows,
            stats: snapshot.stats,
            balances: snapshot.balances,
            signals: snapshot.signals,
            events: snapshot.events,
            fetchState: snapshot.fetchState,
            fetchedAt: snapshot.fetchedAt
        )
    }
    /// The plan Kimi shows the signed-in account, such as "Pro", or `nil`
    /// when `/me` does not answer.
    func fetchPlanName(from url: URL, accessToken: String) async -> String? {
        var request = URLRequest(url: url, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        guard let (data, response) = try? await session.data(for: request),
              (response as? HTTPURLResponse)?.statusCode == 200 else {
            return nil
        }
        return KimiUsageNormalizer.planName(fromUserInfo: data)
    }
    func resolvedUsageURL(
        from credentials: ProviderCredential,
        environment: KimiCodeEnvironment?
    ) throws -> URL {
        if !shouldUseOAuthFile(credentials),
           let customEndpoint = credentials.normalizedCustomEndpoint,
           customEndpoint.hasPrefix("http") {
            guard let baseURL = URL(string: customEndpoint) else {
                throw ProviderFetchError.parsingError("Custom Kimi endpoint is not a valid URL.")
            }

            if baseURL.lastPathComponent == "usages" {
                return baseURL
            }
            return baseURL.appendingPathComponent("usages")
        }

        return environment?.usageURL ?? URL(string: "https://api.kimi.com/coding/v1/usages")!
    }
}
