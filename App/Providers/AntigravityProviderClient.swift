import Foundation







public struct AntigravityProviderClient: UserInitiatedProviderClient {
    public let providerID: ProviderID = .antigravity

    private static let clientID = "1071006060591-tmhssin2h21lcre235vtolojh4g403ep.apps.googleusercontent.com"
    // Installed-app OAuth secrets are public client identifiers, not user credentials.
    private static let clientSecret = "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"
    /// The CLI's own user agent, which names the architecture.
    ///
    /// This is a universal binary, so the process runs whichever slice the OS
    /// picked and the agent has to describe that slice rather than assert
    /// `arm64`. Hardcoding it made every Intel Mac lie to Google's endpoint —
    /// harmless while the app was arm64-only in practice, and a real
    /// misidentification the moment an Intel build ships. A compile-time branch
    /// is the correct source of truth here: each slice reports its own
    /// architecture, which is exactly what the running process is.
    private static let userAgent: String = {
        #if arch(arm64)
        let arch = "arm64"
        #elseif arch(x86_64)
        let arch = "x86_64"
        #else
        let arch = "unknown"
        #endif
        // Google selects the quota schema by client version. The 1.1.9
        // identity omits Argon (and can omit the shared Gemini buckets).
        return "antigravity/cli/1.3.6 (aidev_client; os_type=darwin; arch=\(arch); auth_method=consumer)"
    }()
    private static let tokenURL = URL(string: "https://oauth2.googleapis.com/token")!
    private static let loadCodeAssistURL = URL(
        string: "https://daily-cloudcode-pa.googleapis.com/v1internal:loadCodeAssist"
    )!
    private static let quotaSummaryURL = URL(
        string: "https://daily-cloudcode-pa.googleapis.com/v1internal:retrieveUserQuotaSummary"
    )!

    private let session: URLSession

    public init(session: URLSession = .shared) {
        self.session = session
    }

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

    private func signInData(for access: AntigravitySessionAccess) async throws -> Data {
        let tokenFileURL = access.tokenFileURL
        if FileManager.default.fileExists(atPath: tokenFileURL.path) {
            let values = try tokenFileURL.resourceValues(forKeys: [.isRegularFileKey, .fileSizeKey])
            guard values.isRegularFile == true,
                  let fileSize = values.fileSize,
                  fileSize > 0,
                  fileSize <= 1_048_576 else {
                throw ProviderFetchError.invalidCredential
            }
            return try Data(contentsOf: tokenFileURL, options: .mappedIfSafe)
        }

        guard access.keychainFallbackAllowed else {
            throw ProviderFetchError.credentialExpired(
                "The granted Antigravity folder no longer holds a CLI sign-in. Sign in with agy in that folder again, then refresh Limit Counter."
            )
        }

        #if os(macOS)
        switch await ClaudeCodeSecurityToolReader.read(
            service: AntigravityCLISignIn.keychainService,
            account: AntigravityCLISignIn.keychainAccount
        ) {
        case .payload(let payload):
            guard let data = AntigravityCLISignIn.sessionData(fromKeychainPayload: payload) else {
                throw ProviderFetchError.parsingError("The Antigravity CLI sign-in in the Keychain has an unexpected format.")
            }
            return data
        case .itemNotFound:
            throw ProviderFetchError.credentialExpired(
                "No Antigravity CLI sign-in was found in the folder or the Keychain. Sign in with agy again, then refresh Limit Counter."
            )
        case .failed(let detail):
            throw ProviderFetchError.parsingError("Could not read the Antigravity CLI sign-in from the Keychain: \(detail)")
        }
        #else
        throw ProviderFetchError.notConfigured
        #endif
    }

    private func fetchObservation(access: AntigravitySessionAccess) async throws -> AntigravityUsageObservation {
        let tokenData = try await signInData(for: access)
        let oauthSession: AntigravityOAuthSession
        do {
            oauthSession = try AntigravityOAuthSessionParser.parse(tokenData)
        } catch let providerError as ProviderFetchError {
            throw providerError
        } catch {
            throw ProviderFetchError.parsingError("Antigravity CLI session has an unexpected format.")
        }

        let accessToken = try await usableAccessToken(from: oauthSession)
        let metadata = try await loadCodeAssist(accessToken: accessToken)
        guard let project = metadata.cloudaicompanionProject?
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .nilIfEmpty else {
            throw ProviderFetchError.parsingError("Antigravity did not return a quota project.")
        }

        let summaryData = try await postJSON(
            to: Self.quotaSummaryURL,
            accessToken: accessToken,
            body: ["project": project]
        )
        guard let observation = try AntigravityQuotaSummaryParser.parse(
            summaryData,
            planName: metadata.planName
        ) else {
            throw ProviderFetchError.parsingError("Gemini 5-hour and weekly quota buckets were not present.")
        }
        return observation
    }

    private func usableAccessToken(from oauthSession: AntigravityOAuthSession) async throws -> String {
        if let expiry = oauthSession.expiry,
           expiry.timeIntervalSinceNow > 5 * 60 {
            return oauthSession.accessToken
        }

        guard let refreshToken = oauthSession.refreshToken else {
            throw ProviderFetchError.credentialExpired(
                "The Antigravity CLI session expired. Sign in with agy again, then refresh Limit Counter."
            )
        }

        var request = URLRequest(url: Self.tokenURL, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        var form = URLComponents()
        form.queryItems = [
            URLQueryItem(name: "client_id", value: Self.clientID),
            URLQueryItem(name: "client_secret", value: Self.clientSecret),
            URLQueryItem(name: "grant_type", value: "refresh_token"),
            URLQueryItem(name: "refresh_token", value: refreshToken)
        ]
        request.httpBody = form.percentEncodedQuery?.data(using: .utf8)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw ProviderFetchError.networkError(underlying: error)
        }

        guard let http = response as? HTTPURLResponse else {
            throw ProviderFetchError.unknown
        }
        guard http.statusCode == 200 else {
            if http.statusCode == 400 || http.statusCode == 401 {
                throw ProviderFetchError.credentialExpired(
                    "The Antigravity CLI session could not be refreshed. Sign in with agy again."
                )
            }
            if http.statusCode == 429 { throw ProviderFetchError.rateLimited }
            throw ProviderFetchError.parsingError("Antigravity OAuth returned HTTP \(http.statusCode).")
        }

        struct RefreshResponse: Decodable {
            let accessToken: String

            private enum CodingKeys: String, CodingKey {
                case accessToken = "access_token"
            }
        }

        guard let token = try? JSONDecoder().decode(RefreshResponse.self, from: data).accessToken,
              let normalized = token.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty else {
            throw ProviderFetchError.parsingError("Antigravity OAuth response omitted an access token.")
        }
        return normalized
    }

    private func loadCodeAssist(accessToken: String) async throws -> AntigravityCodeAssistMetadata {
        let data = try await postJSON(
            to: Self.loadCodeAssistURL,
            accessToken: accessToken,
            body: ["metadata": ["ideType": "ANTIGRAVITY"]]
        )
        do {
            return try JSONDecoder().decode(AntigravityCodeAssistMetadata.self, from: data)
        } catch {
            throw ProviderFetchError.parsingError("Antigravity account metadata had an unexpected format.")
        }
    }

    private func postJSON(
        to url: URL,
        accessToken: String,
        body: [String: Any]
    ) async throws -> Data {
        var request = URLRequest(url: url, timeoutInterval: 20)
        request.httpMethod = "POST"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(Self.userAgent, forHTTPHeaderField: "User-Agent")
        request.httpBody = try JSONSerialization.data(withJSONObject: body)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw ProviderFetchError.networkError(underlying: error)
        }

        guard let http = response as? HTTPURLResponse else {
            throw ProviderFetchError.unknown
        }
        switch http.statusCode {
        case 200:
            return data
        case 401, 403:
            throw ProviderFetchError.invalidCredential
        case 429:
            throw ProviderFetchError.rateLimited
        default:
            throw ProviderFetchError.parsingError("Antigravity quota service returned HTTP \(http.statusCode).")
        }
    }
}


// `String.nilIfEmpty` lives module-wide in
// App/Providers/SpendProviderClients/SpendProviderClientsSupport.swift
