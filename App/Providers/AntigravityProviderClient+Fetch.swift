import Foundation

extension AntigravityProviderClient {
    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        try await fetchSnapshot(credentials: credentials, userInitiated: false)
    }

    public func fetchSnapshot(credentials: ProviderCredential?, userInitiated: Bool) async throws -> QuotaSnapshot {
        guard let access = AntigravitySessionAccess.resolve(credentials: credentials) else {
            throw ProviderFetchError.notConfigured
        }
        defer { access.stop() }
        // The coordinator preserves the last good reading and its timestamp on failure.
        let observation = try await fetchObservation(access: access, userInitiated: userInitiated)
        return QuotaSnapshot(
            providerID: .antigravity,
            displayName: ProviderID.antigravity.snapshotDisplayName,
            planName: observation.planName,
            windows: observation.windows,
            events: AGBenchUsageReader.loadEvents(forProviderKey: "antigravity"),
            fetchState: .success,
            fetchedAt: Date()
        )
    }
}
