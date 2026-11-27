import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif

// MARK: - Mock Client

/// Returns static mock data. Used in Phase 1 and for Xcode Previews.
public struct MockProviderClient: ProviderClient {
    public let providerID: ProviderID
    private let snapshot: QuotaSnapshot

    public init(snapshot: QuotaSnapshot) {
        self.providerID = snapshot.providerID
        self.snapshot = snapshot
    }

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        // Simulate a brief network delay for realism
        try await Task.sleep(for: .milliseconds(400))
        return snapshot
    }
}

