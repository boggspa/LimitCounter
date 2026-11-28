import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif

// MARK: - OpenRouter Provider Client










public struct OpenRouterProviderClient: ProviderClient {
    public let providerID: ProviderID = .openrouter
    private let session: URLSession

    /// Always openrouter.ai: the management key never goes to a custom
    /// endpoint.
    private static let creditsURL = URL(string: "https://openrouter.ai/api/v1/credits")!

    public init(session: URLSession = .shared) {
        self.session = session
    }

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        guard let token = credentials?.normalizedAccessToken, !token.isEmpty else {
            throw ProviderFetchError.notConfigured
        }

        let endpoint = credentials?.normalizedCustomEndpoint ?? "https://openrouter.ai/api/v1/auth/key"
        guard let url = URL(string: endpoint) else {
            throw ProviderFetchError.parsingError("Invalid OpenRouter endpoint URL")
        }

        var request = URLRequest(url: url, timeoutInterval: 15)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")

        let (data, response) = try await session.data(for: request)

        guard let http = response as? HTTPURLResponse else {
            throw ProviderFetchError.networkError(underlying: URLError(.badServerResponse))
        }

        // Handle rate limiting
        if http.statusCode == 429 {
            throw ProviderFetchError.rateLimited
        }

        // Handle authentication errors
        if http.statusCode == 401 || http.statusCode == 403 {
            throw ProviderFetchError.credentialExpired("OpenRouter rejected the API key.")
        }

        guard (200..<300).contains(http.statusCode) else {
            throw ProviderFetchError.parsingError("OpenRouter returned HTTP \(http.statusCode)")
        }

        guard data.count <= 1_048_576 else {
            throw ProviderFetchError.parsingError("OpenRouter returned an unexpectedly large response")
        }

        let keyResponse: OpenRouterKeyResponse
        do {
            keyResponse = try JSONDecoder().decode(OpenRouterKeyResponse.self, from: data)
        } catch {
            if let responseString = String(data: data, encoding: .utf8) {
                print("[OpenRouter] Raw response: \(responseString)")
                if responseString.contains("error") || responseString.contains("Error") {
                    throw ProviderFetchError.parsingError("OpenRouter error: \(responseString)")
                }
            }
            throw ProviderFetchError.parsingError("OpenRouter returned unparseable data")
        }

        guard let keyData = keyResponse.data else {
            throw ProviderFetchError.parsingError("OpenRouter response missing 'data' field")
        }

        let fields = credentials?.extraFields ?? [:]
        let credits = await fetchCredits(
            managementKey: managementKey(apiKey: token, keyData: keyData, fields: fields)
        )
        return OpenRouterSnapshotBuilder.snapshot(
            key: keyData,
            credits: credits,
            creditLoaded: fields[OpenRouterCredentialField.creditLoaded]
                .flatMap { Double($0.trimmingCharacters(in: .whitespacesAndNewlines)) },
            now: Date()
        )
    }

    /// The key that may read `/credits`: a management key saved for it, or
    /// the API key itself when that is one.
    private func managementKey(
        apiKey: String,
        keyData: OpenRouterKeyData,
        fields: [String: String]
    ) -> String? {
        if let saved = fields[OpenRouterCredentialField.managementKey]?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !saved.isEmpty {
            return saved
        }
        if keyData.isManagementKey == true || keyData.isProvisioningKey == true {
            return apiKey
        }
        return nil
    }

    private func fetchCredits(managementKey: String?) async -> OpenRouterCreditsReading {
        guard let managementKey else { return .unavailable }

        var request = URLRequest(url: Self.creditsURL, timeoutInterval: 15)
        request.setValue("Bearer \(managementKey)", forHTTPHeaderField: "Authorization")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        guard let (data, response) = try? await session.data(for: request),
              let http = response as? HTTPURLResponse else {
            return .failed
        }
        if http.statusCode == 401 || http.statusCode == 403 {
            return .rejected
        }
        guard (200..<300).contains(http.statusCode),
              data.count <= 1_048_576,
              let credits = (try? JSONDecoder().decode(OpenRouterCreditsResponse.self, from: data))?.data else {
            return .failed
        }
        return .read(credits)
    }
}
