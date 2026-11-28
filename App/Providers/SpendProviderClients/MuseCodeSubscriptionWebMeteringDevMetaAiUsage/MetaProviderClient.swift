import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif

// MARK: - Muse Code subscription web metering (dev.meta.ai/usage)

/// A subscription-quota reading scraped from the Meta Model API usage page.
/// Muse Code subscriptions surface "Current usage" and "Weekly limit" percent
/// meters (plus the weekly reset time) that the CLI does not expose yet.
// MARK: - MetaProviderClient

public struct MetaProviderClient: UserInitiatedProviderClient {

    public let providerID: ProviderID = .meta

    /// Injectable so tests never spawn the real CLI (which would make them
    /// depend on the machine's live Muse subscription).
    let museCliProbe: @Sendable ([String: String], Date, Bool) async -> MuseCliSubscriptionReading?

    public init() {
        museCliProbe = { fields, now, userInitiated in
            await MetaProviderClient.probeMuseCli(
                fields: fields,
                now: now,
                userInitiated: userInitiated
            )
        }
    }

    init(
        museCliProbe: @escaping @Sendable ([String: String], Date, Bool) async -> MuseCliSubscriptionReading?
    ) {
        self.museCliProbe = museCliProbe
    }

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        try await fetchSnapshot(credentials: credentials, userInitiated: false)
    }

}






