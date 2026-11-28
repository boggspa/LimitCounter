import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - ClaudeAccountContext

/// Reads local Claude Code transcript metadata and usage snapshots.
/// If an OAuth token is supplied, fetches live 5-hour/7-day quota meters instead.
/// Everything about one Claude account that differs from another: which
/// keychain items hold its token, which caches hold its readings, and which
/// config folder its transcripts live in.
nonisolated struct ClaudeAccountContext {
    let account: ProviderAccountKey
    let configDir: String?
    let keychainStore: ClaudeKeychainStore
    let cache: ClaudeOAuthResponseCache
    let tokenManager: ClaudeOAuthTokenManager
    let scanCoordinator: ClaudeLocalEventScanCoordinator

    init(account: ProviderAccountKey, credentials: ProviderCredential?) {
        self.account = account
        let configDir = credentials?.normalizedCustomEndpoint
        self.configDir = configDir
        let bookmarkData = credentials?.extraFields?["bookmarkData"].flatMap { Data(base64Encoded: $0) }
            ?? credentials?.bookmarkData
        if account.isPrimary, configDir == nil {
            keychainStore = .primary
        } else {
            keychainStore = .forAccount(account, configDir: configDir, bookmarkData: bookmarkData)
        }
        cache = .forAccount(account)
        tokenManager = .forAccount(account)
        scanCoordinator = .forAccount(account)
    }

    /// Runs Claude Code as this account.
    var cliCommand: String {
        ClaudeConfigDirKeychain.cliCommand(forConfigDir: configDir, defaultConfigDir: ClaudeKeychainStore.defaultConfigDir())
    }

    /// Renews this account's sign-in without spending quota.
    var renewCommand: String {
        ClaudeConfigDirKeychain.renewCommand(forConfigDir: configDir, defaultConfigDir: ClaudeKeychainStore.defaultConfigDir())
    }
}

