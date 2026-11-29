import Foundation








// MARK: - AntigravityProviderClient (extension)

extension AntigravityProviderClient {
    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        try await fetchSnapshot(credentials: credentials, userInitiated: false)
    }

    public func fetchSnapshot(
        credentials: ProviderCredential?,
        userInitiated: Bool
    ) async throws -> QuotaSnapshot {
        guard let access = AntigravitySessionAccess.resolve(credentials: credentials) else {
            throw ProviderFetchError.notConfigured
        }
        defer { access.stop() }
        let tokenFileURL = access.tokenFileURL.standardizedFileURL
        let taskWraithEvents = AGBenchUsageReader.loadEvents(forProviderKey: "antigravity")
        var observation = await AntigravityUsageCache.shared.cachedObservation(for: tokenFileURL)
        var fetchError: Error?

        if await AntigravityUsageCache.shared.beginFetch(for: tokenFileURL, userInitiated: userInitiated) {
            do {
                let fetched = try await fetchObservation(access: access)
                await AntigravityUsageCache.shared.store(fetched, for: tokenFileURL)
                observation = fetched
            } catch {
                fetchError = error
            }
        }

        if let observation {
            return QuotaSnapshot(
                providerID: .antigravity,
                displayName: ProviderID.antigravity.snapshotDisplayName,
                planName: observation.planName,
                windows: observation.windows,
                events: taskWraithEvents,
                fetchState: .success,
                fetchedAt: Date()
            )
        }

        if let providerError = fetchError as? ProviderFetchError {
            throw providerError
        }
        if let fetchError {
            throw ProviderFetchError.networkError(underlying: fetchError)
        }
        throw ProviderFetchError.notConfigured
    }





}
