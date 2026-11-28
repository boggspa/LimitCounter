import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - KimiProviderClient

public struct KimiProviderClient: AccountScopedProviderClient, ProviderPartialRefreshReporting {
    public let providerID: ProviderID = .kimi

    let session: URLSession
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

}

