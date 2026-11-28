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
// MARK: - CursorProviderClient

public struct CursorProviderClient: ProviderClient {
    public let providerID: ProviderID

    let session: URLSession
    private let decoder = JSONDecoder()
    private let cursorUsageAuthRequirementMessage = "Cursor live usage needs a real web session cookie or dashboard-auth token. The local editor DB can still provide cached metadata."

    public init(session: URLSession = .shared) {
        self.session = session
        self.providerID = .cursor
    }

    init(session: URLSession, providerID: ProviderID) {
        self.session = session
        self.providerID = providerID
    }

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        print("[CursorProvider] Starting fetch...")
        // An explicitly imported session owns this account. Do not replace it
        // with the ambient editor token or attach another account's metadata.
        let hasExplicitSession = credentials?.extraFields?["cursorCookieHeader"]?.isEmpty == false
            || credentials?.extraFields?["cursorAuthMode"] == "cookie"
            || credentials?.extraFields?["cursorAuthMode"] == "bearer"
            || (credentials?.normalizedAccessToken?.isEmpty == false
                && credentials?.extraFields?["cursorAuthMode"] != "localState")
        let localState = hasExplicitSession && credentials?.normalizedCustomEndpoint == nil
            ? nil : try? await loadLocalStateSnapshot(credentials: credentials)
        let auth = try await getAuthMaterial(credentials: credentials, localState: localState)

        let dashboardAuth: AuthMaterial?
        if case .localMetadataOnly = auth {
            dashboardAuth = localState?.accessToken.flatMap { $0.isEmpty ? nil : .bearer($0) }
        } else {
            dashboardAuth = auth
        }
        if let dashboardAuth {
            do {
                let modern = try await fetchModernCursorUsage(auth: dashboardAuth, localState: localState)
                print("[CursorProvider] Modern usage endpoint succeeded")
                return modern
            } catch {
                if providerID == .x { throw error }
                print("[CursorProvider] Modern usage endpoint failed (\(error.localizedDescription)) — falling back to legacy path")
            }
        }

        if providerID == .x { throw ProviderFetchError.notConfigured }

        if case .localMetadataOnly = auth {
            return cursorLocalMetadataSnapshot(
                localState: localState,
                now: Date(),
                authNote: cursorUsageAuthRequirementMessage
            )
        }

        print("[CursorProvider] Got auth material, making API call...")

        // Cursor API endpoint for usage
        let url = URL(string: "https://cursor.com/api/usage")!
        var request = URLRequest(url: url)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        switch auth {
        case .cookie(let cookieHeader):
            request.setValue(cookieHeader, forHTTPHeaderField: "Cookie")
            request.setValue("https://cursor.com", forHTTPHeaderField: "Origin")
            request.setValue("https://cursor.com", forHTTPHeaderField: "Referer")
        case .bearer(let token):
            request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        case .localMetadataOnly:
            break
        }

        let (data, response) = try await session.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            throw ProviderFetchError.networkError(underlying: NSError(domain: "CursorProvider", code: -1, userInfo: [NSLocalizedDescriptionKey: "Invalid response"]))
        }

        print("[CursorProvider] HTTP status: \(httpResponse.statusCode)")

        guard httpResponse.statusCode == 200 else {
            if httpResponse.statusCode == 401 || httpResponse.statusCode == 403 {
                if localState != nil {
                    return cursorLocalMetadataSnapshot(
                        localState: localState,
                        now: Date(),
                        authNote: cursorUsageAuthRequirementMessage
                    )
                }

                throw ProviderFetchError.parsingError(
                    cursorUsageAuthRequirementMessage
                )
            }
            throw ProviderFetchError.networkError(underlying: NSError(domain: "CursorProvider", code: httpResponse.statusCode, userInfo: [NSLocalizedDescriptionKey: "HTTP \(httpResponse.statusCode)"]))
        }

        return try parseUsageResponse(data: data, localState: localState)
    }

    enum AuthMaterial {
        case cookie(String)
        case bearer(String)
        case localMetadataOnly
    }


}
