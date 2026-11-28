import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - CodexSessionProviderClient (extension)

extension CodexSessionProviderClient {
    func fetchAccountSnapshot(
        credentials: ProviderCredential?,
        account: ProviderAccountKey,
        userInitiated: Bool
    ) async throws -> QuotaSnapshot {
        guard let stored = credentials else { throw ProviderFetchError.notConfigured }
        let now = Date()
        let defaults = readingDefaults
            ?? UserDefaults(suiteName: "group.com.chrisizatt.LLMUsageCounter")
            ?? .standard
        let resolution = CodexSessionCredentialReader.resolve(
            stored,
            authFile: CodexSessionCredentialReader.readAuthFile(for: stored),
            now: now
        )

        switch resolution {
        case .use(let credential, let identity, let rotatedToken):
            let snapshot = try await fetchUsage(credentials: credential)
            guard let identity else { return snapshot }
            if rotatedToken || !CodexAccountPin.isPinned(stored),
               let token = credential.normalizedAccessToken {
                let updated = CodexAccountPin.updated(stored, accessToken: token, identity: identity)
                await credentialSaver.save(updated, for: account)
            }
            return verified(snapshot, identity: identity, account: account, now: now, defaults: defaults)

        case .switched(let folder, let pinned, let current, let backup):
            let currentIsTracked = !CodexAccountIdentityRegistry.accounts(
                matching: current,
                excluding: account,
                now: now,
                defaults: defaults
            ).isEmpty
            print("[CodexSessionProvider] \(account.rawValue): granted folder is now signed in to another ChatGPT account")

            if let backup,
               let token = backup.normalizedAccessToken,
               let identity = CodexAccountIdentity.decode(accessToken: token) {
                do {
                    let snapshot = try await fetchUsage(credentials: backup)
                    let signal = Self.switchedSignal(
                        folder: folder,
                        currentIsTracked: currentIsTracked,
                        fallback: .savedSession(expiresAt: identity.expiresAt ?? now),
                        now: now
                    )
                    let result = verified(snapshot, identity: identity, account: account, now: now, defaults: defaults)
                    return result.withSignals(result.signals + [signal])
                } catch {
                    print("[CodexSessionProvider] \(account.rawValue): saved session failed: \(error.localizedDescription)")
                }
            }

            if let standIn = CodexVerifiedReadingCache.standIn(
                for: account,
                pinned: pinned,
                now: now,
                defaults: defaults
            ) {
                let signal = Self.switchedSignal(
                    folder: folder,
                    currentIsTracked: currentIsTracked,
                    fallback: .lastReading(takenAt: standIn.fetchedAt),
                    now: now
                )
                return standIn.withSignals([signal])
            }

            throw CodexAccountSwitchedError(
                message: Self.switchedSignal(
                    folder: folder,
                    currentIsTracked: currentIsTracked,
                    fallback: .none,
                    now: now
                ).message
            )
        }
    }
    /// Files a reading fetched with the account's own token: cached for the
    /// stand-in, recorded in the registry, and flagged when another Codex
    /// account in the app reads the same ChatGPT account.
    func verified(
        _ snapshot: QuotaSnapshot,
        identity: CodexAccountIdentity,
        account: ProviderAccountKey,
        now: Date,
        defaults: UserDefaults
    ) -> QuotaSnapshot {
        CodexVerifiedReadingCache.save(snapshot, identity: identity, for: account, defaults: defaults)
        CodexAccountIdentityRegistry.record(identity, for: account, now: now, defaults: defaults)
        let duplicates = CodexAccountIdentityRegistry.accounts(
            matching: identity,
            excluding: account,
            now: now,
            defaults: defaults
        )
        guard !duplicates.isEmpty else { return snapshot }
        let signal = QuotaSignal(
            kind: .scheduledReset,
            title: "Same ChatGPT account as another Codex meter",
            message: "This Codex account and another one here read the same ChatGPT account, so their meters match. Grant each account the CODEX_HOME folder signed in to it in Settings.",
            severity: .warning,
            confidence: 1,
            detectedAt: now
        )
        return snapshot.withSignals(snapshot.signals + [signal])
    }
    func fetchUsage(credentials: ProviderCredential) async throws -> QuotaSnapshot {
        guard let accessToken = credentials.normalizedAccessToken else {
            print("[CodexSessionProvider] Missing access token")
            throw ProviderFetchError.notConfigured
        }
        guard let accountID = credentials.normalizedAccountIdentifier else {
            print("[CodexSessionProvider] Missing account ID")
            throw ProviderFetchError.notConfigured
        }

        print("[CodexSessionProvider] Fetching usage for account: \(accountID.prefix(8))...")

        let request = makeRequest(accessToken: accessToken, accountID: accountID)
        let (data, response) = try await session.data(for: request)

        guard let httpResponse = response as? HTTPURLResponse else {
            print("[CodexSessionProvider] Invalid response type")
            throw ProviderFetchError.unknown
        }

        print("[CodexSessionProvider] HTTP status: \(httpResponse.statusCode)")

        switch httpResponse.statusCode {
        case 200..<300:
            break
        case 401, 403:
            print("[CodexSessionProvider] Authentication failed (\(httpResponse.statusCode))")
            throw ProviderFetchError.invalidCredential
        case 429:
            print("[CodexSessionProvider] Rate limited")
            throw ProviderFetchError.rateLimited
        default:
            print("[CodexSessionProvider] Unexpected status: \(httpResponse.statusCode)")
            if let responseBody = String(data: data, encoding: .utf8) {
                print("[CodexSessionProvider] Response: \(responseBody.prefix(500))")
            }
            throw ProviderFetchError.parsingError("HTTP \(httpResponse.statusCode)")
        }

        if let responseBody = String(data: data, encoding: .utf8) {
            print("[CodexSessionProvider] Response body (first 500 chars): \(responseBody.prefix(500))")
        }

        let payload: CodexUsagePayload
        do {
            payload = try decoder.decode(CodexUsagePayload.self, from: data)
            print("[CodexSessionProvider] Decoded payload - primary: \(payload.primaryWindow != nil), secondary: \(payload.secondaryWindow != nil)")
        } catch {
            print("[CodexSessionProvider] Decode error: \(error)")
            throw ProviderFetchError.parsingError("Unable to decode Codex usage: \(error.localizedDescription)")
        }

        // The banked "usage limit resets" behind the Codex app's panel ride on
        // two sibling endpoints; the usage payload only carries the count.
        let resetCredits = await CodexResetCreditsFetcher(session: session).summary(
            usageCount: payload.resetCredits?.availableCount,
            accessToken: accessToken,
            accountID: accountID
        )
        return normalize(payload: payload, accountID: accountID).withResetCredits(resetCredits)
    }
    func makeRequest(accessToken: String, accountID: String) -> URLRequest {
        var request = URLRequest(url: endpointURL)
        request.httpMethod = "GET"
        request.setValue("Bearer \(accessToken)", forHTTPHeaderField: "Authorization")
        request.setValue(accountID, forHTTPHeaderField: "chatgpt-account-id")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        return request
    }
}
