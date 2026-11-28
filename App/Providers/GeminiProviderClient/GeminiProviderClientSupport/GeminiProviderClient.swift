import Foundation

/// Reads local Gemini CLI history and metadata from the user's machine.
/// This is a no-API, user-controlled source that turns session files into
/// normalized usage snapshots.
///
/// Request Quotas (based on Gemini CLI documentation):
/// - OAuth Personal (Google account): 1,000 requests/day
/// - API Key (free tier): 250 requests/day (Flash model only)
/// - Vertex AI Express: varies by account
// MARK: - Support
// MARK: - GeminiProviderClient
public struct GeminiProviderClient: ProviderClient {
    public let providerID: ProviderID = .gemini

    private let fileManager: FileManager

    // Throttling for CLI-based quota fetch (e.g. 1 minute)
    private static var lastCLIFetch: Date?
    private static var cachedCLIQuota: GeminiCLIQuota?
    private static let cliFetchInterval: TimeInterval = 60

    public init(fileManager: FileManager = .default) {
        self.fileManager = fileManager
    }

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        let rootURL = resolvedGeminiRootURL(credentials: credentials)
        let bookmarkData = geminiBookmarkData(from: credentials)

        // Resolve security-scoped bookmark up front; both the live OAuth read
        // (oauth_creds.json) and the local history scan share it.
        var accessURL = rootURL
        var didStartAccessing = false
        if let bookmarkData,
           let bookmarkedURL = Self.resolvedSecurityScopedURL(from: bookmarkData) {
            accessURL = bookmarkedURL
            didStartAccessing = accessURL.startAccessingSecurityScopedResource()
            print("[GeminiProvider] Using security-scoped bookmark: \(accessURL.path)")
        }
        defer {
            if didStartAccessing {
                accessURL.stopAccessingSecurityScopedResource()
            }
        }

        // Try the live Code Assist quota endpoint first — same source the CLI
        // uses for its `/model` view, so what we render matches `gemini` exactly.
        var liveWindows: [QuotaWindow]? = nil
        if let token = await GeminiOAuthTokenManager.shared.currentAccessToken(geminiRootURL: accessURL) {
            liveWindows = await GeminiLiveQuotaFetcher.fetchWindows(accessToken: token)
        }

        // Always run the local reader so we still surface events, stats,
        // signals, and balances even when the live API is reachable. The local
        // reader's CLI-spawn path is no-op'd in sandbox; we keep its other work.
        let reader = GeminiLocalStateReader(fileManager: fileManager, cliQuota: nil)
        print("[GeminiProvider] Reading local Gemini CLI data from: \(accessURL.path)")

        let local: QuotaSnapshot
        do {
            local = try await runOffMain {
                try reader.loadSnapshot(rootURL: accessURL, credentials: credentials)
            }
        } catch {
            // If the local read fails AND we have live windows, return a
            // synthetic snapshot using only the live data. Otherwise rethrow.
            if let liveWindows, !liveWindows.isEmpty {
                return QuotaSnapshot(
                    providerID: .gemini,
                    displayName: "Gemini CLI",
                    planName: "Google Account",
                    windows: liveWindows,
                    fetchState: .success,
                    fetchedAt: Date()
                )
            }
            throw error
        }

        // Merge: live windows replace the heuristic ones when available;
        // everything else (events, stats, balances, signals) comes from local.
        if let liveWindows, !liveWindows.isEmpty {
            return QuotaSnapshot(
                id: local.id,
                providerID: local.providerID,
                displayName: local.displayName,
                planName: local.planName,
                windows: liveWindows,
                stats: local.stats,
                balances: local.balances,
                signals: local.signals,
                events: local.events,
                fetchState: .success,
                fetchedAt: Date()
            )
        }

        // No live data → fall back to the existing local-only snapshot.
        return local
    }

    /// Hops to a background queue without using `withCheckedThrowingContinuation`
    /// at the call site, so the security-scoped access bracketing stays clean.
    private func runOffMain<T>(_ work: @escaping () throws -> T) async throws -> T {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    continuation.resume(returning: try work())
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    private func fetchCLIQuotaIfNecessary() async -> GeminiCLIQuota? {
        let now = Date()

        var shouldFetch = true
        if let last = Self.lastCLIFetch, now.timeIntervalSince(last) < Self.cliFetchInterval {
            shouldFetch = false
        }

        // Even if within interval, if we have a resetDate that has passed, we should re-fetch
        if let cached = Self.cachedCLIQuota, let resetDate = cached.resetDate, resetDate < now {
            print("[GeminiProvider] Cached resetDate \(resetDate) has passed, forcing re-fetch.")
            shouldFetch = true
        }

        if !shouldFetch, let last = Self.lastCLIFetch {
            print("[GeminiProvider] Using cached CLI quota from \(last)")
            return Self.cachedCLIQuota
        }

        print("[GeminiProvider] Invoking Gemini CLI for real-time quota...")
        let quota = await GeminiCLIExecutor.fetchRealTimeQuota()

        if quota != nil {
            Self.lastCLIFetch = now
            Self.cachedCLIQuota = quota
        }

        return quota
    }

    private func resolvedGeminiRootURL(credentials: ProviderCredential?) -> URL {
        if let customPath = credentials?.normalizedCustomEndpoint, !customPath.isEmpty {
            return URL(fileURLWithPath: customPath)
        }

        let homePath = NSHomeDirectory()
        let realHomePath: String
        if let containerRange = homePath.range(of: "/Library/Containers/") {
            realHomePath = String(homePath[..<containerRange.lowerBound])
        } else {
            realHomePath = homePath
        }
        return URL(fileURLWithPath: realHomePath).appendingPathComponent(".gemini")
    }

    private func geminiBookmarkData(from credentials: ProviderCredential?) -> Data? {
        guard let encoded = credentials?.extraFields?["bookmarkData"],
              let data = Data(base64Encoded: encoded) else {
            return nil
        }

        return data
    }

    private static func resolvedSecurityScopedURL(from bookmarkData: Data) -> URL? {
        var isStale = false
        #if os(macOS)
        let options: URL.BookmarkResolutionOptions = [.withSecurityScope]
        #else
        let options: URL.BookmarkResolutionOptions = []
        #endif
        return try? URL(
            resolvingBookmarkData: bookmarkData,
            options: options,
            relativeTo: nil,
            bookmarkDataIsStale: &isStale
        )
    }
}
