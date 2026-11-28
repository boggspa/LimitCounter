import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif

// MARK: - Kimi Code Provider Client

/// A Kimi Code deployment: where its OAuth tokens are renewed, where its
/// coding API lives, and the CLI credential slot that holds its sign-in.
///
/// Kimi Code 2.1 keeps one sign-in per deployment. The mainland-China service
/// (kimi.com) keeps the original `credentials/kimi-code.json`; any other,
/// including the global kimi.ai service, gets `kimi-code-env-<hash>.json`.
// MARK: - KimiRefreshWarnings

/// Holds the reason the last Kimi snapshot was written without one of its
/// sources, until the sync coordinator collects it.
actor KimiRefreshWarnings {
    private var warning: String?

    func set(_ warning: String?) {
        self.warning = warning
    }

    func take() -> String? {
        defer { warning = nil }
        return warning
    }
}

/// Waits a bounded time for a source without cancelling it.
nonisolated enum KimiSourceWait {
    /// `task`'s value, or `nil` once `seconds` pass first. The task is left
    /// running either way.
    static func value<T>(of task: Task<T, Never>, within seconds: TimeInterval) async -> T? {
        await withCheckedContinuation { (continuation: CheckedContinuation<T?, Never>) in
            let gate = KimiResumeOnce(continuation)
            let timer = Task {
                try? await Task.sleep(nanoseconds: UInt64(max(seconds, 0) * 1_000_000_000))
                gate.resume(nil)
            }
            Task {
                let value = await task.value
                gate.resume(value)
                timer.cancel()
            }
        }
    }
}

nonisolated final class KimiResumeOnce<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T?, Never>?

    init(_ continuation: CheckedContinuation<T?, Never>) {
        self.continuation = continuation
    }

    func resume(_ value: T?) {
        lock.lock()
        let pending = continuation
        continuation = nil
        lock.unlock()
        pending?.resume(returning: value)
    }
}

/// Kimi refresh logging. `print` goes nowhere once the app is launched from
/// Finder, so each source's outcome is logged here instead. Read it back with:
///
///     log show --last 1h --predicate 'subsystem == "com.chrisizatt.LLMUsageCounter" AND category == "kimi"'
///
/// Never pass token material to these: messages are logged `.public`.
/// Response bodies are only ever logged through `redactedShape`, which keeps
/// key names and value types and drops every value.
nonisolated enum KimiLog {
    private static let logger = Logger(
        subsystem: "com.chrisizatt.LLMUsageCounter",
        category: "kimi"
    )

    static func info(_ message: String) {
        logger.notice("\(message, privacy: .public)")
    }

    static func error(_ message: String) {
        logger.error("\(message, privacy: .public)")
    }

    /// An error as the card and the log show it, without request details.
    static func describe(_ error: Error) -> String {
        if let fetchError = error as? ProviderFetchError {
            if case .networkError(let underlying) = fetchError {
                let nsError = underlying as NSError
                return "Network error: \(nsError.localizedDescription) (\(nsError.domain) \(nsError.code))."
            }
            return fetchError.errorDescription ?? "\(fetchError)"
        }
        let nsError = error as NSError
        return "\(nsError.localizedDescription) (\(nsError.domain) \(nsError.code))."
    }

    /// A JSON body's structure with every value replaced by its type, e.g.
    /// `{usages:[{limits:[{detail:{limit:string}}],scope:string}]}`.
    static func redactedShape(of data: Data) -> String {
        guard let object = try? JSONSerialization.jsonObject(with: data) else {
            return "not JSON (\(data.count) bytes)"
        }
        return shape(of: object, depth: 0)
    }

    private static func shape(of value: Any, depth: Int) -> String {
        guard depth < 6 else { return "..." }
        switch value {
        case let dictionary as [String: Any]:
            let fields = dictionary.keys.sorted().map { "\($0):\(shape(of: dictionary[$0]!, depth: depth + 1))" }
            return "{\(fields.joined(separator: ","))}"
        case let array as [Any]:
            guard let first = array.first else { return "[]" }
            return "[\(array.count)x\(shape(of: first, depth: depth + 1))]"
        case is String:
            return "string"
        case let number as NSNumber:
            return CFGetTypeID(number) == CFBooleanGetTypeID() ? "bool" : "number"
        case is NSNull:
            return "null"
        default:
            return "?"
        }
    }
}

public struct KimiProviderClient: AccountScopedProviderClient, ProviderPartialRefreshReporting {
    public let providerID: ProviderID = .kimi

    private let session: URLSession
    private let webMembershipClient: KimiWebMembershipClient
    /// Why the last snapshot was written without one of its sources.
    private let refreshWarnings = KimiRefreshWarnings()

    func takePartialRefreshWarning() async -> String? {
        await refreshWarnings.take()
    }

    /// How long Kimi Code may take before the snapshot is written from the
    /// web session alone. The web 5-hour read runs alongside it.
    private let codeWaitSeconds: TimeInterval
    /// The whole refresh stays under the sync coordinator's 20-second limit
    /// for the provider, leaving time to read local activity afterwards.
    private let refreshBudgetSeconds: TimeInterval

    public init(session: URLSession = .shared) {
        self.session = session
        self.webMembershipClient = KimiWebMembershipClient(
            session: session
        )
        self.codeWaitSeconds = 11
        self.refreshBudgetSeconds = 16
    }

    init(
        session: URLSession,
        persistWebSessionTokens: @escaping (KimiWebSessionTokens) async -> Bool,
        codeWaitSeconds: TimeInterval = 11,
        refreshBudgetSeconds: TimeInterval = 16
    ) {
        self.session = session
        self.webMembershipClient = KimiWebMembershipClient(
            session: session,
            persistTokens: persistWebSessionTokens
        )
        self.codeWaitSeconds = codeWaitSeconds
        self.refreshBudgetSeconds = refreshBudgetSeconds
    }

    init(
        session: URLSession,
        persistAccountWebSessionTokens: @escaping (KimiWebSessionTokens, ProviderAccountKey) async -> Bool
    ) {
        self.session = session
        self.webMembershipClient = KimiWebMembershipClient(
            session: session,
            persistAccountTokens: persistAccountWebSessionTokens
        )
        self.codeWaitSeconds = 11
        self.refreshBudgetSeconds = 16
    }

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        try await fetchSnapshot(credentials: credentials, account: .primary(.kimi), userInitiated: false)
    }

    public func fetchSnapshot(
        credentials: ProviderCredential?,
        account: ProviderAccountKey,
        userInitiated: Bool
    ) async throws -> QuotaSnapshot {
        guard let credentials else { throw ProviderFetchError.notConfigured }
        await refreshWarnings.set(nil)

        // Kimi Code's API (CLI sign-in or Console key) and the kimi.ai web
        // session are independent sources, read side by side. A fault or a
        // stall in either must never stop the other from producing a
        // snapshot: until this was so, a Kimi CLI token renewal that failed
        // before its request aborted the whole refresh, and the card kept
        // its last snapshot for hours while the web session answered fine.
        let hasWebSession = KimiWebMembershipClient.hasWebSession(credentials)
        let webClient = webMembershipClient
        let deadline = Date().addingTimeInterval(refreshBudgetSeconds)
        let codeTask = Task { () -> Result<QuotaSnapshot, Error> in
            do {
                return .success(try await fetchCodeSnapshot(credentials: credentials))
            } catch {
                return .failure(error)
            }
        }
        let fiveHourTask = Task { () -> KimiWebSessionOutcome in
            guard hasWebSession else { return KimiWebSessionOutcome() }
            return await Self.webReport(webClient, credentials: credentials, account: account, monthly: false, fiveHour: true)
        }

        // No task is cancelled when its wait runs out: a token renewal in
        // flight must still persist its rotated token, or the next refresh
        // presents a spent one.
        let code = await KimiSourceWait.value(
            of: codeTask,
            within: min(codeWaitSeconds, deadline.timeIntervalSinceNow)
        ) ?? .failure(ProviderFetchError.parsingError(
            "Kimi Code did not answer within \(Int(codeWaitSeconds)) seconds."
        ))
        var web = await KimiSourceWait.value(of: fiveHourTask, within: deadline.timeIntervalSinceNow)
            ?? KimiWebSessionOutcome(failure: "kimi.ai did not answer in time")

        // Kimi Code's own monthly window is the signed-in account's, so the
        // browser session is only asked for one when Kimi Code has none,
        // including when Kimi Code did not answer at all. It is asked after
        // the 5-hour read so a renewal that read made is reused, not spent.
        let codeHasMonthly = (try? code.get())?.windows.contains { $0.windowKind == .monthly } ?? false
        if hasWebSession, !codeHasMonthly {
            let monthlyTask = Task {
                await Self.webReport(webClient, credentials: credentials, account: account, monthly: true, fiveHour: false)
            }
            let monthly = await KimiSourceWait.value(of: monthlyTask, within: deadline.timeIntervalSinceNow)
                ?? KimiWebSessionOutcome(failure: "kimi.ai did not answer the monthly reading in time")
            web = web.adding(monthly)
        }

        let assembled = try Self.assemble(code: code, web: web, webSessionStored: hasWebSession)
        await refreshWarnings.set(assembled.warning)

        // Best-effort augmentation: read local Kimi CLI session logs.
        // so per-turn activity events surface on the heatmap. Returns [] if
        // the sandbox denies the read (typical when the user only granted a
        // bookmark to `kimi-code.json` itself).
        let hasOwnFolder = credentials.normalizedCustomEndpoint.map { !$0.hasPrefix("http") } == true
            || credentials.kimiBookmarkData != nil
        let cliEvents = account.isPrimary || hasOwnFolder ? loadLocalKimiEvents(credentials: credentials) : []
        // Additional source: AGBench's unified usage.json tracks every
        // run the user invokes through TaskWraith, including Kimi runs.
        // For users who drive activity through AGBench this is the
        // richer signal (61 records vs whatever wire.jsonl has on its
        // own). No-op when the user hasn't granted the bookmark.
        let agbenchEvents = account.isPrimary ? AGBenchUsageReader.loadEvents(forProviderKey: "kimi") : []
        let combinedEvents = cliEvents + agbenchEvents
        let merged = mergeEvents(into: assembled.snapshot, events: combinedEvents)
        // Preserve historical events whose source `wire.jsonl` has aged
        // past the 30-day modification-date window in
        // `KimiLocalTranscriptReader`. Same fix as Claude.
        return enrichEventsWithHistory(
            merged.withAccount(slot: account.slot, label: nil, fingerprint: merged.accountFingerprint),
            account: account
        )
    }

    private static func webReport(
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

    /// Combines what each source answered into one snapshot, plus the reason
    /// a source was missing (shown beside the fresh card) when a source that
    /// is set up failed. Throws only when neither source produced a reading.
    ///
    /// Kimi Code's monthly window is the signed-in account's and wins over
    /// the browser session's, which may belong to a different Kimi account.
    /// The web session's 5-hour reading wins over Kimi Code's: `/usages` has
    /// been seen to report 0% for a window Kimi had already closed.
    static func assemble(
        code: Result<QuotaSnapshot, Error>,
        web: KimiWebSessionOutcome,
        webSessionStored: Bool,
        now: Date = Date()
    ) throws -> (snapshot: QuotaSnapshot, warning: String?) {
        let reading = web.reading
        switch code {
        case .success(let apiSnapshot):
            let hasCodeMonthly = apiSnapshot.windows.contains { $0.windowKind == .monthly }
            var snapshot = hasCodeMonthly
                ? apiSnapshot
                : mergeMonthlyUsage(reading?.monthly, into: apiSnapshot)
            snapshot = mergeFiveHourUsage(reading?.fiveHour, into: snapshot)

            var warning: String?
            if webSessionStored, reading?.fiveHour == nil || (!hasCodeMonthly && reading?.monthly == nil) {
                let reason = web.failure ?? "no reading"
                warning = reading?.fiveHour == nil
                    ? "kimi.ai web session: \(reason). The 5H meter shows Kimi Code's reading."
                    : "kimi.ai web session: \(reason)."
            }
            KimiLog.info(
                "snapshot: 5H from \(reading?.fiveHour != nil ? "kimi.ai web session" : "Kimi Code"), "
                + "monthly from \(hasCodeMonthly ? "Kimi Code" : (reading?.monthly != nil ? "kimi.ai web session" : "nowhere"))"
            )
            if let warning { KimiLog.error(warning) }
            return (snapshot, warning)

        case .failure(let codeError):
            let codeReason = KimiLog.describe(codeError)
            guard let reading, reading.fiveHour != nil || reading.monthly != nil else {
                KimiLog.error(
                    "no snapshot: Kimi Code failed (\(codeReason)); "
                    + (webSessionStored ? "kimi.ai web session: \(web.failure ?? "no reading")" : "no kimi.ai web session stored")
                )
                throw codeError
            }
            var snapshot = QuotaSnapshot(
                providerID: .kimi,
                displayName: "Kimi Code",
                planName: nil,
                windows: [],
                fetchState: .success,
                fetchedAt: now
            )
            snapshot = mergeMonthlyUsage(reading.monthly, into: snapshot)
            snapshot = mergeFiveHourUsage(reading.fiveHour, into: snapshot)
            var warning = "Kimi Code: \(codeReason) Showing the kimi.ai web session's readings."
            if let webFailure = web.failure {
                warning += " kimi.ai web session: \(webFailure)."
            }
            KimiLog.error("snapshot from kimi.ai web session only: \(warning)")
            return (snapshot, warning)
        }
    }

    /// Kimi Code's own reading: the CLI sign-in or Console key, `/usages`
    /// and `/me`. Throws on any fault; `fetchSnapshot` decides what that
    /// means for the card.
    private func fetchCodeSnapshot(credentials: ProviderCredential) async throws -> QuotaSnapshot {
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
    private static func mergeFiveHourUsage(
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

    private static func mergeMonthlyUsage(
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

    private func loadLocalKimiEvents(credentials: ProviderCredential) -> [UsageEvent] {
        let kimiRootURL = resolvedKimiRoot(from: credentials)
        let bookmarkData = credentials.kimiBookmarkData
            ?? credentials.extraFields?["bookmarkData"].flatMap { Data(base64Encoded: $0) }

        var accessURL = kimiRootURL
        var didStartAccessing = false

        if let bookmarkData {
            #if os(macOS)
            var isStale = false
            if let resolved = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: .withSecurityScope,
                bookmarkDataIsStale: &isStale
            ) {
                // If the bookmark was for `kimi-code.json`, walk up to the
                // Kimi config root so `sessions/` is reachable when (and only
                // when) the sandbox grants enclosing-directory access.
                if resolved.lastPathComponent.hasSuffix(".json") {
                    accessURL = resolved.deletingLastPathComponent().deletingLastPathComponent()
                } else if resolved.lastPathComponent == "credentials" {
                    accessURL = resolved.deletingLastPathComponent()
                } else {
                    accessURL = resolved
                }
                didStartAccessing = accessURL.startAccessingSecurityScopedResource()
            }
            #endif
        }

        defer {
            if didStartAccessing {
                accessURL.stopAccessingSecurityScopedResource()
            }
        }

        return KimiLocalTranscriptReader.loadEvents(kimiRootURL: accessURL)
    }

    /// Resolves the Kimi config root in a sandbox-aware way.
    /// Used as the fallback path before/after attempting bookmark resolution.
    private func resolvedKimiRoot(from credentials: ProviderCredential) -> URL {
        if let endpoint = credentials.normalizedCustomEndpoint, !endpoint.isEmpty {
            let url = URL(fileURLWithPath: endpoint)
            // If the credential points to `kimi-code.json`, navigate up to
            // the selected Kimi config root.
            return url.lastPathComponent.hasSuffix(".json")
                ? url.deletingLastPathComponent().deletingLastPathComponent()
                : url
        }

        let homePath = NSHomeDirectory()
        let realHome: String
        if let r = homePath.range(of: "/Library/Containers/") {
            realHome = String(homePath[..<r.lowerBound])
        } else {
            realHome = homePath
        }
        let home = URL(fileURLWithPath: realHome)
        let currentRoot = home.appendingPathComponent(".kimi-code")
        return FileManager.default.fileExists(atPath: currentRoot.path)
            ? currentRoot
            : home.appendingPathComponent(".kimi")
    }

    /// Returns a copy of `snapshot` with `events` attached (no-op when empty).
    private func mergeEvents(into snapshot: QuotaSnapshot, events: [UsageEvent]) -> QuotaSnapshot {
        guard !events.isEmpty else { return snapshot }
        let sorted = events.sorted { $0.timestamp > $1.timestamp }
        let capped = Array(sorted.prefix(1000))
        return QuotaSnapshot(
            id: snapshot.id,
            providerID: snapshot.providerID,
            displayName: snapshot.displayName,
            planName: snapshot.planName,
            windows: snapshot.windows,
            stats: snapshot.stats,
            balances: snapshot.balances,
            signals: snapshot.signals,
            events: capped,
            fetchState: snapshot.fetchState,
            fetchedAt: snapshot.fetchedAt
        )
    }

    private func resolvedAuthorization(from credentials: ProviderCredential) async throws -> KimiAuthorization {
        if shouldUseOAuthFile(credentials) {
            return try await authorizationFromOAuthFile(credentials)
        }

        guard let token = credentials.normalizedAccessToken else {
            throw ProviderFetchError.notConfigured
        }
        return KimiAuthorization(accessToken: token, environment: nil)
    }

    private func shouldUseOAuthFile(_ credentials: ProviderCredential) -> Bool {
        if credentials.extraFields?["kimiAuthMode"] == "oauthFile" {
            return true
        }

        guard credentials.normalizedAccessToken == nil,
              let endpoint = credentials.normalizedCustomEndpoint else {
            return false
        }

        return KimiCodeSignIn.isCLITokenFileName(URL(fileURLWithPath: endpoint).lastPathComponent)
    }

    private func authorizationFromOAuthFile(_ credentials: ProviderCredential) async throws -> KimiAuthorization {
        guard let access = resolvedOAuthFileAccess(from: credentials) else {
            throw ProviderFetchError.notConfigured
        }

        let didStartAccessing = access.scopeURL.startAccessingSecurityScopedResource()
        defer {
            if didStartAccessing {
                access.scopeURL.stopAccessingSecurityScopedResource()
            }
        }

        // Located inside the grant: the folder's `config.toml` says which
        // deployment, and so which token file, the CLI is using now.
        let selected = KimiCodeSignIn.locate(from: access.selectedURL)
        let migrated = migratedSignIn(from: selected)
        let signIn: KimiCodeSignIn
        if credentials.kimiBookmarkData == nil,
           let migrated,
           FileManager.default.isReadableFile(atPath: migrated.fileURL.path) {
            signIn = migrated
        } else {
            signIn = selected
        }

        let accessToken = try await KimiOAuthRefreshCoordinator.shared.accessToken(
            signIn: signIn,
            session: session,
            refreshDisabledMessage: migrated != nil && signIn == selected
                ? "Kimi Code moved its live session to ~/.kimi-code. Import ~/.kimi-code in Kimi settings so Limit Counter can resume refreshes."
                : nil
        )
        return KimiAuthorization(accessToken: accessToken, environment: signIn.environment)
    }

    /// The same sign-in in `~/.kimi-code`, for one still selected in the
    /// `~/.kimi` folder Kimi Code 0.26 moved away from.
    private func migratedSignIn(from signIn: KimiCodeSignIn) -> KimiCodeSignIn? {
        guard signIn.configRoot.lastPathComponent == ".kimi" else { return nil }

        return KimiCodeSignIn.locate(
            from: signIn.configRoot
                .deletingLastPathComponent()
                .appendingPathComponent(".kimi-code", isDirectory: true)
        )
    }

    private func resolvedOAuthFileAccess(from credentials: ProviderCredential) -> KimiOAuthFileAccess? {
        if let bookmarkData = credentials.kimiBookmarkData {
            #if os(macOS)
            var isStale = false
            if let resolvedURL = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: .withSecurityScope,
                bookmarkDataIsStale: &isStale
            ) {
                return KimiOAuthFileAccess(selectedURL: resolvedURL, scopeURL: resolvedURL)
            }
            #endif
        }

        guard let path = credentials.normalizedCustomEndpoint else {
            return nil
        }
        let fileURL = URL(fileURLWithPath: path)
        return KimiOAuthFileAccess(selectedURL: fileURL, scopeURL: fileURL)
    }

    /// The plan Kimi shows the signed-in account, such as "Pro", or `nil`
    /// when `/me` does not answer.
    private func fetchPlanName(from url: URL, accessToken: String) async -> String? {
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

    private func resolvedUsageURL(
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

nonisolated struct KimiAuthorization {
    let accessToken: String
    /// The deployment a CLI sign-in belongs to; `nil` for a Console API key.
    let environment: KimiCodeEnvironment?
}

private extension ProviderCredential {
    var kimiBookmarkData: Data? {
        if let bookmarkData {
            return bookmarkData
        }
        guard let bookmarkBase64 = extraFields?["bookmarkData"] else {
            return nil
        }
        return Data(base64Encoded: bookmarkBase64)
    }
}

nonisolated struct KimiOAuthFileAccess {
    /// The folder or file the user granted, for `KimiCodeSignIn.locate`.
    let selectedURL: URL
    let scopeURL: URL
}

nonisolated struct KimiOAuthFile: Decodable {
    let accessToken: String
    let refreshToken: String?
    let expiresAt: TimeInterval
    let expiresIn: TimeInterval?
    let scope: String?
    let tokenType: String?

    private enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case expiresAt = "expires_at"
        case expiresIn = "expires_in"
        case scope
        case tokenType = "token_type"
    }
}

nonisolated struct KimiOAuthRefreshResponse: Decodable {
    let accessToken: String
    let refreshToken: String
    let expiresIn: TimeInterval
    let scope: String?
    let tokenType: String?

    private enum CodingKeys: String, CodingKey {
        case accessToken = "access_token"
        case refreshToken = "refresh_token"
        case expiresIn = "expires_in"
        case scope
        case tokenType = "token_type"
    }
}

nonisolated enum KimiOAuthRefreshFailure: Error {
    case rejected
}
