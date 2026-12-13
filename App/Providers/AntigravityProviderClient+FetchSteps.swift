import CryptoKit
import Foundation








// MARK: - AntigravityProviderClient (extension)

extension AntigravityProviderClient {

    func signInData(for access: AntigravitySessionAccess, userInitiated: Bool) async throws -> Data {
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
                "The granted Antigravity folder no longer holds a CLI sign-in. Sign in with agy in that folder again."
            )
        }

        #if os(macOS)
        let service = AntigravityCLISignIn.keychainService
        let account = AntigravityCLISignIn.keychainAccount
        let outcome = try await Self.readKeychainSignIn(
            userInitiated: userInitiated,
            inspection: ClaudeCodeKeychainAccessInspector.inspect(service: service, account: account),
            readSilently: { ClaudeKeychainStore.readData(service: service, account: account, interactive: false) },
            readWithTool: { await ClaudeCodeSecurityToolReader.read(service: service, account: account) }
        )
        switch outcome {
        case .payload(let payload):
            guard let data = AntigravityCLISignIn.sessionData(fromKeychainPayload: payload) else {
                throw ProviderFetchError.parsingError("The Antigravity CLI sign-in in the Keychain has an unexpected format.")
            }
            return data
        case .itemNotFound:
            throw ProviderFetchError.credentialExpired(
                "No Antigravity CLI sign-in was found in the folder or the Keychain. Sign in with agy again."
            )
        case .failed(let detail):
            throw ProviderFetchError.parsingError("Could not read the Antigravity CLI sign-in from the Keychain: \(detail)")
        }
        #else
        throw ProviderFetchError.notConfigured
        #endif
    }

    static func readKeychainSignIn(
        userInitiated: Bool,
        inspection: ClaudeCodeKeychainItemInspection,
        readSilently: () -> Data?,
        readWithTool: () async -> ClaudeCodeSecurityToolReader.Outcome
    ) async throws -> ClaudeCodeSecurityToolReader.Outcome {
        let access: ClaudeCodeKeychainItemAccess
        switch inspection {
        case .found(let inspected): access = inspected
        case .notFound where !userInitiated: return .itemNotFound
        case .notFound, .failed: access = .unknown
        }
        if access.thisApp == .trusted || access.securityTool != .trusted,
           let payload = readSilently() {
            return .payload(payload)
        }
        guard access.securityTool == .trusted || userInitiated else {
            throw ProviderFetchError.credentialExpired(
                "Antigravity’s Keychain sign-in needs approval. Click Refresh to allow access."
            )
        }
        return await readWithTool()
    }

    func fetchObservation(access: AntigravitySessionAccess, userInitiated: Bool) async throws -> AntigravityUsageObservation {
        let tokenData = try await signInData(for: access, userInitiated: userInitiated)
        let oauthSession: AntigravityOAuthSession
        do {
            oauthSession = try AntigravityOAuthSessionParser.parse(tokenData)
        } catch let providerError as ProviderFetchError {
            throw providerError
        } catch {
            throw ProviderFetchError.parsingError("Antigravity CLI session has an unexpected format.")
        }

        let accessToken = try await usableAccessToken(
            from: oauthSession,
            source: access.tokenFileURL.standardizedFileURL,
            tokenData: tokenData
        )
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
    func usableAccessToken(from oauthSession: AntigravityOAuthSession, source: URL, tokenData: Data) async throws -> String {
        if let expiry = oauthSession.expiry,
           expiry.timeIntervalSinceNow > AntigravityRenewedTokens.expiryBuffer {
            return oauthSession.accessToken
        }

        guard let refreshToken = oauthSession.refreshToken else {
            throw ProviderFetchError.credentialExpired(
                "The Antigravity CLI session expired. Sign in with agy again."
            )
        }

        let fingerprint = SHA256.hash(data: tokenData)
        if let token = await renewedTokens.token(for: source, matching: fingerprint) {
            return token
        }

        let requestedAt = Date()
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
            let expiresIn: TimeInterval?

            private enum CodingKeys: String, CodingKey {
                case accessToken = "access_token"
                case expiresIn = "expires_in"
            }
        }

        guard let refresh = try? JSONDecoder().decode(RefreshResponse.self, from: data),
              let normalized = refresh.accessToken.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty else {
            throw ProviderFetchError.parsingError("Antigravity OAuth response omitted an access token.")
        }
        if let lifetime = refresh.expiresIn {
            await renewedTokens.store(
                normalized, for: source, fingerprint: fingerprint, expiry: requestedAt.addingTimeInterval(lifetime)
            )
        }
        return normalized
    }
    func loadCodeAssist(accessToken: String) async throws -> AntigravityCodeAssistMetadata {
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
    func postJSON(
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
            await renewedTokens.invalidate(accessToken)
            throw ProviderFetchError.invalidCredential
        case 429:
            throw ProviderFetchError.rateLimited
        default:
            throw ProviderFetchError.parsingError("Antigravity quota service returned HTTP \(http.statusCode).")
        }
    }
}
