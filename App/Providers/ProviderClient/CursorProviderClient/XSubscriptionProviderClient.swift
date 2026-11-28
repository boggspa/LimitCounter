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
// MARK: - XSubscriptionProviderClient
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
