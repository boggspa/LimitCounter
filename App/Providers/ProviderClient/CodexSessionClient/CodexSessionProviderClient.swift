import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif

// MARK: - Codex Session Client

/// Who a Codex token belongs to, read from the ChatGPT claims the access token
/// carries. `accountID` is the ChatGPT workspace, which everyone in a Team
/// workspace shares; `accountUserID` is the person within it.
// MARK: - CodexSessionProviderClient

/// Fetches Codex usage via the ChatGPT-authenticated session (the "wham/usage" endpoint).
/// Returns 5-hour and 7-day rolling windows used by the Codex CLI.
public struct CodexSessionProviderClient: AccountScopedProviderClient {
    public let providerID: ProviderID = .openai

    let session: URLSession
    let decoder = JSONDecoder()
    let endpointURL = URL(string: "https://chatgpt.com/backend-api/wham/usage")!
    let readingDefaults: UserDefaults?
    let credentialSaver: any CodexCredentialSaving
    private let apiUsageLane: APIUsageReportLane

    public init(session: URLSession = .shared) {
        self.init(session: session, readingDefaults: nil, credentialSaver: KeychainCodexCredentialSaver())
    }

    /// `readingDefaults` holds the verified readings and the identity
    /// registry; `nil` is the app group.
    init(
        session: URLSession,
        readingDefaults: UserDefaults?,
        credentialSaver: any CodexCredentialSaving,
        apiUsageLane: APIUsageReportLane = .shared
    ) {
        self.session = session
        self.readingDefaults = readingDefaults
        self.credentialSaver = credentialSaver
        self.apiUsageLane = apiUsageLane
    }

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        try await fetchSnapshot(credentials: credentials, account: .primary(.openai), userInitiated: false)
    }

    public func fetchSnapshot(
        credentials: ProviderCredential?,
        account: ProviderAccountKey,
        userInitiated: Bool
    ) async throws -> QuotaSnapshot {
        let snapshot = try await fetchAccountSnapshot(credentials: credentials, account: account, userInitiated: userInitiated)
        // The organisation's API bill rides beside the ChatGPT subscription
        // meters as its own Usage Credits row; it never replaces them.
        return await apiUsageLane.attaching(.openai, to: snapshot, credentials: credentials)
    }

}
