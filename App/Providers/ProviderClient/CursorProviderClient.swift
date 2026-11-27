import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif

// MARK: - Cursor Provider Client

/// Reads a Cursor web session cookie or local state token and fetches usage.
/// The unified subscription has its own card; legacy Cursor and Grok keep
/// their identities and credentials. All reads use the connected Cursor seat.
public struct XSubscriptionProviderClient: ProviderClient {
    public let providerID: ProviderID = .x
    private let client: CursorProviderClient

    public init(session: URLSession = .shared) {
        client = CursorProviderClient(session: session, providerID: .x)
    }

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        guard credentials != nil else { throw ProviderFetchError.notConfigured }
        return try await client.fetchSnapshot(credentials: credentials)
    }
}

public struct CursorProviderClient: ProviderClient {
    public let providerID: ProviderID

    private let session: URLSession
    private let decoder = JSONDecoder()
    private let cursorUsageAuthRequirementMessage = "Cursor live usage needs a real web session cookie or dashboard-auth token. The local editor DB can still provide cached metadata."

    public init(session: URLSession = .shared) {
        self.session = session
        self.providerID = .cursor
    }

    fileprivate init(session: URLSession, providerID: ProviderID) {
        self.session = session
        self.providerID = providerID
    }

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        print("[CursorProvider] Starting fetch...")
        // An explicitly imported session owns this account. Do not replace it
        // with the ambient editor token or attach another account's metadata.
        let hasExplicitSession = credentials?.extraFields?["cursorCookieHeader"]?.isEmpty == false
            || credentials?.extraFields?["cursorAuthMode"] == "cookie"
            || credentials?.extraFields?["cursorAuthMode"] == "bearer"
            || (credentials?.normalizedAccessToken?.isEmpty == false
                && credentials?.extraFields?["cursorAuthMode"] != "localState")
        let localState = hasExplicitSession && credentials?.normalizedCustomEndpoint == nil
            ? nil : try? await loadLocalStateSnapshot(credentials: credentials)
        let auth = try await getAuthMaterial(credentials: credentials, localState: localState)

        let dashboardAuth: AuthMaterial?
        if case .localMetadataOnly = auth {
            dashboardAuth = localState?.accessToken.flatMap { $0.isEmpty ? nil : .bearer($0) }
        } else {
            dashboardAuth = auth
        }
        if let dashboardAuth {
            do {
                let modern = try await fetchModernCursorUsage(auth: dashboardAuth, localState: localState)
                print("[CursorProvider] Modern usage endpoint succeeded")
                return modern
            } catch {
                if providerID == .x { throw error }
                print("[CursorProvider] Modern usage endpoint failed (\(error.localizedDescription)) — falling back to legacy path")
            }
        }

        if providerID == .x { throw ProviderFetchError.notConfigured }

        if case .localMetadataOnly = auth {
            return cursorLocalMetadataSnapshot(
                localState: localState,
                now: Date(),
                authNote: cursorUsageAuthRequirementMessage
            )
        }

        print("[CursorProvider] Got auth material, making API call...")

        // Cursor API endpoint for usage
        let url = URL(string: "https://cursor.com/api/usage")!
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        switch auth {
        case .cookie(let cookieHeader):
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
            request.setValue("https://cursor.com", forHTTPHeaderField: "Origin")
            request.setValue("https://cursor.com", forHTTPHeaderField: "Referer")
        case .bearer(let token):
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        case .localMetadataOnly:
            break
        }

        let (data, response) = try await session.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw ProviderFetchError.networkError(underlying: NSError(domain: "CursorProvider", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid response"]))
        }

        print("[CursorProvider] HTTP status: \(httpResponse.statusCode)")

        guard httpResponse.statusCode == 200 else {
            if httpResponse.statusCode == 401 || httpResponse.statusCode == 403 {
                if localState != nil {
                    return cursorLocalMetadataSnapshot(
                        localState: localState,
                        now: Date(),
                        authNote: cursorUsageAuthRequirementMessage
                    )
                }

                throw ProviderFetchError.parsingError(
                    cursorUsageAuthRequirementMessage
                )
            }
            throw ProviderFetchError.networkError(underlying: NSError(domain: "CursorProvider", code: httpResponse.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(httpResponse.statusCode)"]))
        }

        return try parseUsageResponse(data: data, localState: localState)
    }

    /// Read the same three dashboard surfaces used by Cursor's Plan & Usage
    /// view. Billing dates and included-usage reset dates are distinct.
    /// These private Connect-RPC schemas come from the shipped Cursor client.
    private func fetchModernCursorUsage(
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

    private func fetchCursorDashboardData(method: String, auth: AuthMaterial) async throws -> Data {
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

    private func parseModernCursorUsage(
        json: [String: Any],
        plan: [String: Any]?,
        bot: [String: Any]?,
        localState: CursorLocalStateSnapshot?
    ) throws -> QuotaSnapshot {
        func number(_ value: Any?) -> Double? {
            let result = (value as? NSNumber)?.doubleValue ?? (value as? String).flatMap(Double.init)
            return result.flatMap { $0.isFinite ? $0 : nil }
        }
        func date(_ value: Any?) -> Date? {
            if let string = value as? String, let date = ISO8601Timestamp.date(from: string) { return date }
            if let timestamp = value as? [String: Any], let seconds = number(timestamp["seconds"]) {
                return Date(timeIntervalSince1970: seconds + (number(timestamp["nanos"]) ?? 0) / 1_000_000_000)
            }
            return number(value).map { Date(timeIntervalSince1970: $0 / 1000) }
        }

        let planUsage = json["planUsage"] as? [String: Any] ?? [:]
        let planInfo = plan?["planInfo"] as? [String: Any] ?? [:]
        let includedPeriod = (planInfo["includedUsagePeriod"] as? String)?.uppercased()
        let hasWeeklyIncludedPeriod = number(planInfo["includedUsagePeriod"]) == 2
            || includedPeriod == "WEEKLY" || includedPeriod == "INCLUDED_USAGE_PERIOD_WEEKLY"
        // Newly created weekly subscriptions need not have merged old accounts.
        // An explicit weekly plan period also identifies the shared allowance.
        let isUnified = plan?["isMerged"] as? Bool == true || bot?["isUnified"] as? Bool == true
            || hasWeeklyIncludedPeriod
        let planName = cursorPlanName(
            from: planInfo["planName"] as? String ?? bot?["cursorPlanName"] as? String,
            localMembershipType: localState?.membershipType
        )
        let supplemental = cursorSupplementalContent(localState: localState, now: Date())

        if providerID == .x && !isUnified {
            throw ProviderFetchError.parsingError("This session does not report a unified X Subscription. Connect the Cursor account in your X Subscription; legacy plans remain under Cursor and Grok.")
        }
        if providerID == .x, bot?["includedLimitZero"] as? Bool == true,
           (number(planUsage["limit"]) ?? 0) <= 0 {
            throw ProviderFetchError.parsingError("This X Subscription seat reports no included weekly allowance.")
        }
        if providerID == .cursor && isUnified {
            return QuotaSnapshot(
                providerID: .cursor, displayName: "Cursor", planName: planName,
                windows: [], stats: supplemental.stats,
                signals: supplemental.signals + [QuotaSignal(
                    kind: .unexpectedRecovery, title: "Shared allowance is under X",
                    message: "This account uses The X Subscription. Connect X in Providers to track the weekly pool shared by Cursor, Grok and Grok Bot.",
                    severity: .info, announcementEligible: false
                )],
                events: cursorActivityEvents(from: localState), fetchState: .success, fetchedAt: Date()
            )
        }

        let billingResetDate = date(json["billingCycleEnd"] ?? planInfo["billingCycleEnd"])
        let resetDate = isUnified
            ? date(planInfo["includedUsageResetsAt"]) ?? date(bot?["nextResetTimestampUtc"])
            : billingResetDate
        let totalPercent: Double?
        if let limit = number(planUsage["limit"]), limit > 0,
           let used = number(planUsage["includedSpend"]), used >= 0 {
            totalPercent = min(100, max(0, used / limit * 100))
        } else {
            totalPercent = number(planUsage["totalPercentUsed"])
                ?? (isUnified && bot?["isUnified"] as? Bool == true ? number(bot?["usagePercent"]) : nil)
        }

        var windows: [QuotaWindow] = []

        if let total = totalPercent, total >= 0 {
            windows.append(
                QuotaWindow(
                    label: isUnified ? "Shared Weekly" : "Included in \(planName)",
                    windowKind: isUnified ? .weekly : .monthly,
                    used: total,
                    total: 100,
                    resetDate: resetDate,
                    unit: "%",
                    subtitle: isUnified ? "Shared by Cursor, Grok and Grok Bot" : "Total plan usage this cycle"
                )
            )
        }
        if !isUnified, let auto = number(planUsage["autoPercentUsed"]) {
            windows.append(
                QuotaWindow(
                    label: "Auto + Composer",
                    windowKind: .monthly,
                    used: auto,
                    total: 100,
                    resetDate: resetDate,
                    unit: "%",
                    subtitle: "Agent / Composer usage"
                )
            )
        }
        if !isUnified, let api = number(planUsage["apiPercentUsed"]) {
            windows.append(
                QuotaWindow(
                    label: "API",
                    windowKind: .monthly,
                    used: api,
                    total: 100,
                    resetDate: resetDate,
                    unit: "%",
                    subtitle: "API model usage"
                )
            )
        }

        // A legacy Bot grant is a separate weekly meter on the Cursor account.
        // Unified Bot usage is already in the X pool and must not be duplicated.
        if !isUnified, let used = number(bot?["usagePercent"]), used >= 0,
           bot?["includedLimitZero"] as? Bool != true {
            windows.append(QuotaWindow(
                label: "Grok Bot Weekly", windowKind: .weekly,
                used: used, total: 100, resetDate: date(bot?["nextResetTimestampUtc"]), unit: "%",
                subtitle: "Legacy Grok Bot allowance billed through Cursor"
            ))
        }

        // Paid additional usage keeps its monthly billing reset even when the
        // included pool resets weekly. Amounts from this surface are cents.
        var balances: [QuotaBalance] = []
        if let spend = json["spendLimitUsage"] as? [String: Any] {
            let individualLimit = number(spend["individualLimit"]) ?? 0
            let individualRemaining = number(spend["individualRemaining"]) ?? 0
            if individualLimit > 0 {
                let usedCents = max(0, individualLimit - individualRemaining)
                balances.append(
                    QuotaBalance(
                        label: isUnified ? "Additional Usage Budget" : "On-Demand Spend",
                        amount: individualRemaining / 100.0,
                        unit: "USD",
                        subtitle: "\((usedCents / 100).compactString) of \((individualLimit / 100).compactString) USD on-demand used",
                        resetDate: billingResetDate
                    )
                )
            }
        }

        guard !windows.isEmpty else {
            throw ProviderFetchError.parsingError("The dashboard did not report a measured usage percentage. Refresh the connected session and try again.")
        }

        let events = cursorActivityEvents(from: localState)

        return QuotaSnapshot(
            providerID: providerID,
            displayName: providerID.displayName,
            planName: planName,
            windows: windows,
            stats: providerID == .x ? [] : supplemental.stats,
            balances: balances,
            signals: supplemental.signals,
            events: providerID == .x ? [] : events.sorted { $0.timestamp > $1.timestamp },
            fetchState: .success,
            fetchedAt: Date()
        )
    }

    private enum AuthMaterial {
        case cookie(String)
        case bearer(String)
        case localMetadataOnly
    }

    private func getAuthMaterial(credentials: ProviderCredential?, localState: CursorLocalStateSnapshot?) async throws -> AuthMaterial {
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

    #if os(macOS)
    private func loadLocalStateSnapshot(credentials: ProviderCredential?) async throws -> CursorLocalStateSnapshot? {
        var bookmarkData: Data?
        if let bookmarkBase64 = credentials?.extraFields?["bookmarkData"],
           let data = Data(base64Encoded: bookmarkBase64) {
            bookmarkData = data
        }

        return try readLocalStateSnapshot(
            bookmarkData: bookmarkData,
            customPath: credentials?.normalizedCustomEndpoint
        )
    }

    private func shouldTreatCredentialTokenAsLocalMetadataOnly(
        _ token: String,
        credentials: ProviderCredential?
    ) -> Bool {
        if credentials?.extraFields?["cursorAuthMode"] == "localState" {
            return true
        }

        guard looksLikeJWT(token) else { return false }

        let hasLocalStatePath = credentials?.normalizedCustomEndpoint?.hasSuffix("state.vscdb") == true
        let hasBookmark = credentials?.extraFields?["bookmarkData"]?.isEmpty == false
        let hasExplicitWebCredential = credentials?.extraFields?["cursorCookieHeader"]?.isEmpty == false
            || credentials?.extraFields?["cursorAuthMode"] == "cookie"
            || credentials?.extraFields?["cursorAuthMode"] == "bearer"

        return (hasLocalStatePath || hasBookmark) && !hasExplicitWebCredential
    }

    private func looksLikeJWT(_ token: String) -> Bool {
        token.split(separator: ".").count == 3
    }

    private func readLocalStateSnapshot(
        bookmarkData: Data? = nil,
        customPath: String? = nil
    ) throws -> CursorLocalStateSnapshot? {
        let context = cursorStateAccessContext(bookmarkData: bookmarkData, customPath: customPath)
        let stateDBURL = context.stateDBURL

        let isAccessing = (context.accessScopeURL ?? stateDBURL).startAccessingSecurityScopedResource()
        defer {
            if isAccessing {
                (context.accessScopeURL ?? stateDBURL).stopAccessingSecurityScopedResource()
            }
        }

        guard FileManager.default.isReadableFile(atPath: stateDBURL.path) else {
            return nil
        }

        guard let db = openCursorSnapshotDatabase(at: stateDBURL) else {
            return nil
        }
        defer { sqlite3_close(db) }

        let accessToken = readCursorStateValue(from: db, key: "cursorAuth/accessToken")
        let refreshToken = readCursorStateValue(from: db, key: "cursorAuth/refreshToken")
        let cachedEmail = readCursorStateValue(from: db, key: "cursorAuth/cachedEmail")
        let membershipType = readCursorStateValue(from: db, key: "cursorAuth/stripeMembershipType")
            ?? readCursorStateValue(from: db, key: "cursorAuth/cachedMembershipType")
        let signUpType = readCursorStateValue(from: db, key: "cursorAuth/cachedSignUpType")

        let jwtPayload = decodeJWTPayload(accessToken ?? refreshToken)
        let sessionExpiry = cursorSessionExpiry(from: jwtPayload)
        let authSubject = jwtPayload?["sub"] as? String

        let uniqueCursorUserID: String?
        if let rawAlwaysLocal = readCursorStateValue(from: db, key: "anysphere.cursor-always-local"),
           let data = rawAlwaysLocal.data(using: .utf8),
           let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            uniqueCursorUserID = json["unique_cpp_user_id"] as? String
        } else {
            uniqueCursorUserID = nil
        }

        let dailyStats = readCursorDailyStats(from: db)
        let now = Date()
        let monthStart = Calendar.current.date(byAdding: .day, value: -30, to: now) ?? now
        let recentStats = dailyStats.filter { $0.date >= monthStart }

        let recentCommit: CursorRecentCommitMetadata?
        if let rawRecentCommit = readCursorStateValue(from: db, key: "aiCodeTracking.recentCommit"),
           let data = rawRecentCommit.data(using: .utf8),
           let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
            recentCommit = CursorRecentCommitMetadata(json: json)
        } else {
            recentCommit = nil
        }

        if accessToken == nil,
           cachedEmail == nil,
           membershipType == nil,
           dailyStats.isEmpty,
           recentCommit == nil,
           uniqueCursorUserID == nil {
            return nil
        }

        return CursorLocalStateSnapshot(
            accessToken: accessToken,
            cachedEmail: cachedEmail,
            membershipType: membershipType,
            signUpType: signUpType,
            authSubject: authSubject,
            sessionExpiry: sessionExpiry,
            uniqueCursorUserID: uniqueCursorUserID,
            aiTrackingDayCount30d: recentStats.count,
            composerSuggestedLines30d: recentStats.reduce(0) { $0 + $1.composerSuggestedLines },
            composerAcceptedLines30d: recentStats.reduce(0) { $0 + $1.composerAcceptedLines },
            tabSuggestedLines30d: recentStats.reduce(0) { $0 + $1.tabSuggestedLines },
            tabAcceptedLines30d: recentStats.reduce(0) { $0 + $1.tabAcceptedLines },
            dailyStats: dailyStats,
            recentCommit: recentCommit
        )
    }

    private func readCursorDailyStats(from db: OpaquePointer) -> [CursorDailyStat] {
        let query = """
        SELECT value
        FROM ItemTable
        WHERE key LIKE 'aiCodeTracking.dailyStats.%'
        ORDER BY key ASC;
        """

        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK, let statement else {
            return []
        }
        defer { sqlite3_finalize(statement) }

        var stats: [CursorDailyStat] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let textPointer = sqlite3_column_text(statement, 0) else { continue }
            let rawValue = String(cString: textPointer)
            guard let data = rawValue.data(using: .utf8),
                  let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  let stat = CursorDailyStat(json: json) else {
                continue
            }
            stats.append(stat)
        }

        return stats
    }

    private func readCursorStateValue(from db: OpaquePointer, key: String) -> String? {
        let query = "SELECT value FROM ItemTable WHERE key = ? LIMIT 1;"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK, let statement else {
            return nil
        }
        defer { sqlite3_finalize(statement) }

        let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        _ = key.withCString { cString in
            sqlite3_bind_text(statement, 1, cString, -1, transientDestructor)
        }

        guard sqlite3_step(statement) == SQLITE_ROW,
              let textPointer = sqlite3_column_text(statement, 0) else {
            return nil
        }

        return String(cString: textPointer)
    }

    private func decodeJWTPayload(_ token: String?) -> [String: Any]? {
        guard let token else { return nil }
        let parts = token.split(separator: ".")
        guard parts.count == 3 else { return nil }

        var payload = String(parts[1])
        let remainder = payload.count % 4
        if remainder != 0 {
            payload.append(String(repeating: "=", count: 4 - remainder))
        }

        let normalized = payload
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")

        guard let data = Data(base64Encoded: normalized),
              let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }

        return json
    }

    private func cursorSessionExpiry(from payload: [String: Any]?) -> Date? {
        if let exp = payload?["exp"] as? Double {
            return Date(timeIntervalSince1970: exp)
        }
        if let exp = payload?["exp"] as? Int {
            return Date(timeIntervalSince1970: Double(exp))
        }
        if let exp = payload?["exp"] as? NSNumber {
            return Date(timeIntervalSince1970: exp.doubleValue)
        }
        return nil
    }

    private func cursorStateAccessContext(
        bookmarkData: Data?,
        customPath: String?
    ) -> (accessScopeURL: URL?, stateDBURL: URL) {
        let fallbackStateDBURL = resolvedStateDBURL(customPath: customPath)

        if let bookmarkData {
            print("[CursorProvider] Resolving security-scoped bookmark...")
            do {
                let resolvedURL = try resolveSecurityScopedURL(from: bookmarkData)
                print("[CursorProvider] Resolved bookmark to: \(resolvedURL.path)")
                if isDirectory(resolvedURL) {
                    return (resolvedURL, cursorStateDBURL(for: resolvedURL))
                }
                return (resolvedURL, cursorStateDBURL(for: resolvedURL))
            } catch {
                print("[CursorProvider] Failed to resolve bookmark: \(error), falling back to configured path")
            }
        }

        if let customPath, !customPath.isEmpty {
            print("[CursorProvider] Using configured file path: \(customPath)")
            let url = cursorStateDBURL(for: URL(fileURLWithPath: customPath))
            return (nil, url)
        }

        print("[CursorProvider] No bookmark data, using direct path")
        return (nil, fallbackStateDBURL)
    }

    private func openCursorSnapshotDatabase(at url: URL) -> OpaquePointer? {
        for candidate in cursorDatabaseCandidates(for: url) {
            guard FileManager.default.isReadableFile(atPath: candidate.path) else { continue }

            var db: OpaquePointer?
            let uri = candidate.absoluteString + "?mode=ro&immutable=1"
            if sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK,
               let db {
                return db
            }

            if let db {
        sqlite3_close(db)
    }

}

        return nil
    }

    private func cursorDatabaseCandidates(for url: URL) -> [URL] {
        let stateDBURL = cursorStateDBURL(for: url)

        if stateDBURL.lastPathComponent == "state.vscdb.backup" {
            return [
                stateDBURL,
                stateDBURL.deletingLastPathComponent().appendingPathComponent("state.vscdb")
            ]
        }

        guard stateDBURL.lastPathComponent == "state.vscdb" else {
            return [stateDBURL]
        }

        return [
            stateDBURL,
            stateDBURL.deletingLastPathComponent().appendingPathComponent("state.vscdb.backup")
        ]
    }

    private func resolvedStateDBURL(customPath: String?) -> URL {
        if let customPath, !customPath.isEmpty {
            return cursorStateDBURL(for: URL(fileURLWithPath: customPath))
        }

        let homePath = NSHomeDirectory()
        let realHomePath: String
        if let containerRange = homePath.range(of: "/Library/Containers/") {
            realHomePath = String(homePath[..<containerRange.lowerBound])
        } else {
            realHomePath = homePath
        }
        let realHome = URL(fileURLWithPath: realHomePath)

        return realHome.appendingPathComponent("Library/Application Support/Cursor/User/globalStorage/state.vscdb")
    }

    private func cursorStateDBURL(for url: URL) -> URL {
        if url.lastPathComponent == "state.vscdb" || url.lastPathComponent == "state.vscdb.backup" {
            return url
        }

        if isDirectory(url) || url.hasDirectoryPath || url.pathExtension.isEmpty {
            return url.appendingPathComponent("state.vscdb")
        }

        return url
    }

    private func resolveSecurityScopedURL(from bookmarkData: Data) throws -> URL {
        var isStale = false
        let resolvedURL = try URL(
            resolvingBookmarkData: bookmarkData,
            options: .withSecurityScope,
            bookmarkDataIsStale: &isStale
        )
        print("[CursorProvider] Bookmark is stale: \(isStale)")
        return resolvedURL
    }

    private func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return false
        }
        return isDirectory.boolValue
    }
    #else
    private func loadLocalStateSnapshot(credentials: ProviderCredential?) async throws -> CursorLocalStateSnapshot? {
        _ = credentials
        return nil
    }

    private func shouldTreatCredentialTokenAsLocalMetadataOnly(
        _ token: String,
        credentials: ProviderCredential?
    ) -> Bool {
        _ = token
        // iOS builds don't read local Cursor state, so the token is treated as web auth.
        return credentials?.extraFields?["cursorAuthMode"] == "localState"
    }
    #endif

    private func parseUsageResponse(data: Data, localState: CursorLocalStateSnapshot?) throws -> QuotaSnapshot {
        let now = Date()

        guard let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProviderFetchError.parsingError("Invalid JSON response")
        }

        print("[CursorProvider] Response JSON: \(json)")

        var windows: [QuotaWindow] = []
        let monthStart = parseResetDate(from: json["startOfMonth"] as? String) ?? {
            if let dateString = json["start_of_month"] as? String {
                return parseResetDate(from: dateString)
            }
            return nil
        }()

        let planName = cursorPlanName(
            from: json["plan"] as? String ?? json["tier"] as? String ?? json["plan_type"] as? String,
            localMembershipType: localState?.membershipType
        )
        let supplemental = cursorSupplementalContent(localState: localState, now: now)
        let stats = supplemental.stats
        let signals = supplemental.signals

        if let modelBlock = firstUsageBlock(in: json) {
            let fastUsed = number(in: modelBlock, keys: ["numRequests", "requestsUsed", "fastRequestsUsed", "premiumRequestsUsed"])
            let fastTotal = number(in: modelBlock, keys: ["numRequestsTotal", "requestLimit", "fastRequestsLimit", "premiumRequestsLimit"])

            if fastUsed > 0 || fastTotal > 0 {
                windows.append(
                    QuotaWindow(
                        label: "Fast Requests",
                        windowKind: .monthly,
                        used: fastUsed,
                        total: fastTotal > 0 ? fastTotal : nil,
                        resetDate: monthStart,
                        unit: "requests",
                        subtitle: "Premium model requests"
                    )
                )
            }

            let tokenUsed = number(in: modelBlock, keys: ["numTokens", "tokensUsed"])
            let tokenTotal = number(in: modelBlock, keys: ["maxTokenUsage", "tokenLimit"])
            if tokenUsed > 0 || tokenTotal > 0 {
                windows.append(
                    QuotaWindow(
                        label: "Token Usage",
                        windowKind: .monthly,
                        used: tokenUsed,
                        total: tokenTotal > 0 ? tokenTotal : nil,
                        resetDate: monthStart,
                        unit: "tokens",
                        subtitle: "Model token usage"
                    )
                )
            }
        }

        if windows.isEmpty {
            // Backward-compatible fallback for older payload shapes.
            let fastUsed = number(in: json, keys: ["fastRequestsUsed", "premiumRequestsUsed"])
            let fastTotal = number(in: json, keys: ["fastRequestsLimit", "premiumRequestsLimit"])
            let fastReset = parseResetDate(from: json["resetDate"] as? String)

            if fastUsed > 0 || fastTotal > 0 {
                windows.append(
                    QuotaWindow(
                        label: "Fast Requests",
                        windowKind: .monthly,
                        used: fastUsed,
                        total: fastTotal > 0 ? fastTotal : nil,
                        resetDate: fastReset,
                        unit: "requests",
                        subtitle: "Premium model requests"
                    )
                )
            }

            let slowUsed = number(in: json, keys: ["slowRequestsUsed", "requestsUsed"])
            if slowUsed > 0 {
                windows.append(
                    QuotaWindow(
                        label: "Slow Requests",
                        windowKind: .monthly,
                        used: slowUsed,
                        total: nil,
                        resetDate: nil,
                        unit: "requests",
                        subtitle: "Unlimited with Pro plan"
                    )
                )
            }
        }

        // Zero-usage placeholder. The API returned success but the user
        // hasn't burned any requests this month (numRequests=0,
        // numTokens=0, and limits often null too on Pro). Without this,
        // the card renders empty under the header — visually
        // indistinguishable from a broken integration. Emit a single
        // labelled window so the user can see "Cursor is connected,
        // just unused yet". We only show this on a recognised plan so
        // we don't paper over genuine misconfigurations.
        if windows.isEmpty, !planName.isEmpty {
            windows.append(
                QuotaWindow(
                    label: "Fast Requests",
                    windowKind: .monthly,
                    used: 0,
                    total: nil,
                    resetDate: monthStart,
                    unit: "requests",
                    subtitle: "No usage yet this month"
                )
            )
        }

        let events = cursorActivityEvents(from: localState)

        return QuotaSnapshot(
            providerID: .cursor,
            displayName: "Cursor",
            planName: planName,
            windows: windows,
            stats: stats,
            signals: signals,
            events: events.sorted { $0.timestamp > $1.timestamp },
            fetchState: .success,
            fetchedAt: now
        )
    }

    private func cursorLocalMetadataSnapshot(
        localState: CursorLocalStateSnapshot?,
        now: Date,
        authNote: String
    ) -> QuotaSnapshot {
        let supplemental = cursorSupplementalContent(
            localState: localState,
            now: now,
            authNote: authNote
        )

        return QuotaSnapshot(
            providerID: .cursor,
            displayName: "Cursor",
            planName: cursorPlanName(from: nil, localMembershipType: localState?.membershipType),
            windows: [],
            stats: supplemental.stats,
            signals: supplemental.signals,
            events: cursorActivityEvents(from: localState),
            fetchState: .success,
            fetchedAt: now
        )
    }

    private func cursorActivityEvents(from localState: CursorLocalStateSnapshot?) -> [UsageEvent] {
        guard let dailyStats = localState?.dailyStats else { return [] }
        return dailyStats
            .sorted { $0.date > $1.date }
            .map { stat in
                UsageEvent(
                    timestamp: stat.date,
                    // Cursor dailyStats is request-count based. Treat as activity, not tokens, so
                    // the heatmap "today" token total doesn't get wildly inflated.
                    tokens: nil,
                    model: "Cursor",
                    type: .bucket
                )
            }
    }

    private func cursorSupplementalContent(
        localState: CursorLocalStateSnapshot?,
        now: Date,
        authNote: String? = nil
    ) -> (stats: [QuotaStat], signals: [QuotaSignal]) {
        var stats: [QuotaStat] = []
        var signals: [QuotaSignal] = []

        if let authNote {
            signals.append(
                QuotaSignal(
                    kind: .unexpectedRecovery,
                    title: "Live usage needs a web session",
                    message: authNote,
                    severity: .warning,
                    detectedAt: now
                )
            )
        }

        guard let localState else {
            return (stats, signals)
        }

        if let sessionExpiry = localState.sessionExpiry {
            let daysLeft = max(0, sessionExpiry.timeIntervalSince(now) / 86_400)
            stats.append(
                QuotaStat(
                    label: "Session Days Left",
                    value: daysLeft,
                    unit: "days",
                    subtitle: "Based on the locally cached Cursor session token"
                )
            )
        }

        if localState.aiTrackingDayCount30d > 0 {
            stats.append(
                QuotaStat(
                    label: "Tracked AI Days",
                    value: Double(localState.aiTrackingDayCount30d),
                    unit: "days",
                    subtitle: "Local AI coding history rows from the last 30 days"
                )
            )
        }

        if localState.composerSuggestedLines30d > 0 || localState.composerAcceptedLines30d > 0 {
            stats.append(
                QuotaStat(
                    label: "30D Composer Suggested",
                    value: Double(localState.composerSuggestedLines30d),
                    unit: "lines",
                    subtitle: "Cursor composer lines suggested locally"
                )
            )
            stats.append(
                QuotaStat(
                    label: "30D Composer Accepted",
                    value: Double(localState.composerAcceptedLines30d),
                    unit: "lines",
                    subtitle: "Cursor composer lines accepted locally"
                )
            )
        }

        if localState.tabSuggestedLines30d > 0 || localState.tabAcceptedLines30d > 0 {
            stats.append(
                QuotaStat(
                    label: "30D Tab Suggested",
                    value: Double(localState.tabSuggestedLines30d),
                    unit: "lines",
                    subtitle: "Cursor tab lines suggested locally"
                )
            )
            stats.append(
                QuotaStat(
                    label: "30D Tab Accepted",
                    value: Double(localState.tabAcceptedLines30d),
                    unit: "lines",
                    subtitle: "Cursor tab lines accepted locally"
                )
            )
        }

        if let aiPercentage = localState.recentCommit?.aiPercentage {
            stats.append(
                QuotaStat(
                    label: "Recent Commit AI %",
                    value: aiPercentage,
                    unit: "%",
                    subtitle: "AI share reported on the most recent tracked commit"
                )
            )
        }

        if let cachedEmail = localState.cachedEmail, !cachedEmail.isEmpty {
            signals.append(
                QuotaSignal(
                    kind: .unexpectedRecovery,
                    title: "Local Cursor account detected",
                    // Not the address: this signal is cached in the App Group
                    // and uploaded in the CloudKit payload, so the email would
                    // leave the machine. The membership tier the same local
                    // state reports has its own signal below and is the part
                    // worth showing.
                    message: "Using locally cached Cursor account metadata.",
                    severity: .info,
                    detectedAt: now
                )
            )
        }

        if authNote == nil,
           let membershipType = localState.membershipType,
           !membershipType.isEmpty {
            let membershipPlanName = cursorPlanName(
                from: membershipType,
                localMembershipType: nil
            )
            signals.append(
                QuotaSignal(
                    kind: .unexpectedRecovery,
                    title: "Membership cached as \(membershipPlanName)",
                    message: "Cursor's local state reports the cached membership tier as `\(membershipType)`.",
                    severity: .info,
                    detectedAt: now
                )
            )
        }

        return (stats, signals)
    }

    private func parseResetDate(from string: String?) -> Date? {
        guard let string = string else { return nil }
        return ISO8601Timestamp.date(from: string)
    }

    private func firstUsageBlock(in json: [String: Any]) -> [String: Any]? {
        let prioritizedKeys = [
            "gpt-4",
            "gpt-4o",
            "claude-3.5-sonnet",
            "sonnet",
            "fast",
            "usage"
        ]

        for key in prioritizedKeys {
            if let block = json[key] as? [String: Any] {
                return block
            }
        }

        return json.values.compactMap { $0 as? [String: Any] }.first
    }

    private func number(in json: [String: Any], keys: [String]) -> Double {
        for key in keys {
            if let value = json[key] as? Double { return value }
            if let value = json[key] as? Int { return Double(value) }
            if let value = json[key] as? NSNumber { return value.doubleValue }
            if let value = json[key] as? String, let number = Double(value) { return number }
        }
        return 0
    }

    private func cursorPlanName(from rawValue: String?, localMembershipType: String?) -> String {
        let normalized = rawValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let fallback = localMembershipType?.trimmingCharacters(in: .whitespacesAndNewlines)

        guard let rawValue = (normalized?.isEmpty == false ? normalized : fallback),
              !rawValue.isEmpty else {
            return "Plan"
        }

        switch rawValue.lowercased() {
        case "pro":
            return "Pro"
        case "pro_plus", "pro plus", "pro-plus", "pro+":
            return "Pro +"
        case "free":
            return "Free"
        case "business":
            return "Business"
        default:
            return rawValue.capitalized
        }
    }
}

