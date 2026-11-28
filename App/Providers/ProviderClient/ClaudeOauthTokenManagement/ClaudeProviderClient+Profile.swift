import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif



// MARK: - ClaudeProviderClient (extension)

extension ClaudeProviderClient {
    func fetchOAuthProfile(token: String) async -> ClaudeOAuthProfileInfo? {
        guard let url = URL(string: "https://api.anthropic.com/api/oauth/profile") else {
            return nil
        }

        var request = URLRequest(url: url, timeoutInterval: 3)
        request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
        request.setValue("oauth-2025-04-20", forHTTPHeaderField: "anthropic-beta")

        do {
            let (data, response) = try await URLSession.shared.data(for: request)
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                print("[ClaudeProvider] OAuth profile unavailable; retaining credential plan metadata")
                return nil
            }

            let profile = try JSONDecoder().decode(ClaudeOAuthProfileResponse.self, from: data)
            return ClaudeOAuthProfileInfo(plan: profile.planInfo, accountFingerprint: profile.accountFingerprint,
                                          organizationID: profile.organization?.uuid)
        } catch {
            print("[ClaudeProvider] OAuth profile lookup failed; retaining credential plan metadata")
            return nil
        }
    }
}
