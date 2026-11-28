import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif

// MARK: - Claude OAuth Token Management

/// Resolved Claude subscription tier, preferably derived from the live OAuth
/// profile and backed by the mirrored keychain metadata when profile lookup
/// is unavailable.
// MARK: - ClaudeProviderClient

public struct ClaudeProviderClient: UserInitiatedProviderClient, AccountScopedProviderClient {
    public let providerID: ProviderID = .claude

    let fileManager: FileManager
    private let apiUsageLane: APIUsageReportLane
    let subscriptionWaitSeconds: TimeInterval
    let subscriptionFetcher: ((ProviderCredential?, ProviderAccountKey, Bool) async throws -> QuotaSnapshot)?

    public init(fileManager: FileManager = .default) {
        self.init(fileManager: fileManager, apiUsageLane: .shared)
    }

    init(
        fileManager: FileManager = .default,
        apiUsageLane: APIUsageReportLane,
        subscriptionWaitSeconds: TimeInterval = 12,
        subscriptionFetcher: ((ProviderCredential?, ProviderAccountKey, Bool) async throws -> QuotaSnapshot)? = nil
    ) {
        self.fileManager = fileManager
        self.apiUsageLane = apiUsageLane
        self.subscriptionWaitSeconds = subscriptionWaitSeconds
        self.subscriptionFetcher = subscriptionFetcher
    }

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        try await fetchSnapshot(credentials: credentials, userInitiated: false)
    }

    public func fetchSnapshot(
        credentials: ProviderCredential?,
        userInitiated: Bool
    ) async throws -> QuotaSnapshot {
        try await fetchSnapshot(credentials: credentials, account: .primary(.claude), userInitiated: userInitiated)
    }

    public func fetchSnapshot(
        credentials: ProviderCredential?,
        account: ProviderAccountKey,
        userInitiated: Bool
    ) async throws -> QuotaSnapshot {
        // Console reporting must run even when Claude Code is signed out or
        // its subscription read fails. Both sources start independently.
        async let apiReport = apiUsageLane.report(for: .anthropic, credentials: credentials, userInitiated: userInitiated)
        do {
            let snapshot: QuotaSnapshot
            if APIUsageCredentialField.adminKey(for: .anthropic, in: credentials) != nil {
                snapshot = try await subscriptionSnapshotWithinBudget(credentials: credentials, account: account, userInitiated: userInitiated).get()
            } else {
                snapshot = try await fetchAccountSnapshot(credentials: credentials, account: account, userInitiated: userInitiated)
            }
            return await snapshot.withAPIUsage(apiReport)
        } catch {
            guard let report = await apiReport else { throw error }
            let cached = ClaudeOAuthResponseCache.forAccount(account).staleFallback()
            return QuotaSnapshot(
                providerID: .claude, displayName: "Claude Code", planName: cached?.planName ?? "Console API",
                windows: cached?.windows ?? [], stats: cached?.stats ?? [], balances: cached?.balances ?? [],
                signals: [QuotaSignal(kind: .unexpectedRecovery, title: "Claude Code usage unavailable",
                                      message: error.localizedDescription, severity: .warning,
                                      announcementEligible: false)],
                events: cached?.events ?? [],
                fetchState: report.amount != nil ? .success : .error,
                fetchedAt: cached?.fetchedAt ?? report.fetchedAt,
                accountSlot: account.slot,
                accountFingerprint: cached?.accountFingerprint
            ).withAPIUsage(report)
        }
    }

    // Claude rebuilds bounded heatmap buckets from local transcripts on each
    // successful scan, so it does not use the raw-event history merge above.

    // MARK: - OAuth Live Quota

}

