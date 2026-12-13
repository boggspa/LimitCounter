import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - AccountScopedProviderClient

/// A client whose caches, keychain items or local folders differ per account.
/// The coordinator prefers this entry point when a client offers it; clients
/// without per-account state never need to know which slot they serve.
public protocol AccountScopedProviderClient: ProviderClient {
    func fetchSnapshot(
        credentials: ProviderCredential?,
        account: ProviderAccountKey,
        userInitiated: Bool
    ) async throws -> QuotaSnapshot
}


// MARK: - ProviderPartialRefreshReporting

/// A client whose refresh can succeed with one of its sources down. The sync
/// coordinator shows the reason beside the fresh snapshot, so a partial
/// reading is never silent.
protocol ProviderPartialRefreshReporting {
    func takePartialRefreshWarning() async -> String?
}


// MARK: - UserInitiatedProviderClient

/// A client that distinguishes manual from automatic refreshes.
public protocol UserInitiatedProviderClient: ProviderClient {
    func fetchSnapshot(
        credentials: ProviderCredential?,
        userInitiated: Bool
    ) async throws -> QuotaSnapshot
}

