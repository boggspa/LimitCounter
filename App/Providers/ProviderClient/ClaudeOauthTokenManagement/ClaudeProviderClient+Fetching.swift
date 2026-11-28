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
    func fetchAccountSnapshot(
        credentials: ProviderCredential?,
        account: ProviderAccountKey,
        userInitiated: Bool
    ) async throws -> QuotaSnapshot {
        let context = ClaudeAccountContext(account: account, credentials: credentials)
        // Resolution order:
        //   1. Token typed/pasted in Settings (always honored as-is)
        //   2. Our cached copy of Claude Code's OAuth token, while it is fresh
        //      and the CLI has not rewritten its item since we copied it
        //   3. A re-read of Claude Code's keychain item (silent in background)
        //   4. ~/.claude/.oauth_token file (headless / CI installs)
        let storedToken = credentials?.normalizedAccessToken
        let manualToken = storedToken?.hasPrefix("sk-ant-admin") == true ? nil : storedToken
        let claudeCodeKeychainFallbackEnabled = ClaudeOAuthCredentialPolicy.isClaudeCodeKeychainFallbackEnabled(in: credentials)
        let claudeCodeReadBudget = ClaudeOAuthCredentialPolicy.makeClaudeCodeKeychainReadBudget(
            enabled: claudeCodeKeychainFallbackEnabled,
            userInitiated: userInitiated
        )
        var oauthToken = manualToken
        var tokenAllowsKeychainRecovery = false
        var tokenAllowsKeychainPlanLookup = false
        var requiresUserInitiatedKeychainRecovery = false
        var requiresKeychainReapproval = false

        if oauthToken == nil {
            // An explicit refresh is the user asking us to try properly, so
            // it lifts the throttle that spaces out background reads.
            if userInitiated {
                await context.tokenManager.resetReadThrottle()
            }
            let resolution = await context.tokenManager.currentAccessTokenFromKeychain(
                readBudget: claudeCodeReadBudget,
                store: context.keychainStore
            )
            switch resolution {
            case .token(let token):
                oauthToken = token
            case .requiresUserInitiatedRecovery:
                requiresUserInitiatedKeychainRecovery = true
            case .requiresKeychainReapproval:
                requiresKeychainReapproval = true
            case .unavailable:
                break
            }
            // Recovering from a rejected token means reading Claude Code's
            // item again, so it needs the same opt-in the first read did.
            tokenAllowsKeychainRecovery = oauthToken != nil && claudeCodeReadBudget != nil
            tokenAllowsKeychainPlanLookup = oauthToken != nil
        }
        if oauthToken == nil {
            oauthToken = Self.autoDetectedOAuthTokenFile(configDir: context.configDir)
        }
        if oauthToken == nil, requiresUserInitiatedKeychainRecovery {
            let renew = context.renewCommand
            let message = userInitiated
                ? "No usable Claude Code sign-in for this account. Run `\(renew)`, then refresh again. If it says you are signed out, start `\(context.cliCommand)` and use /login."
                : "Claude Code's sign-in for this account has expired, and only its CLI can renew it. Run `\(renew)` (it uses no quota), then refresh."
            throw ProviderFetchError.credentialExpired(message)
        }
        if oauthToken == nil, requiresKeychainReapproval {
            // Background refreshes never put up the macOS dialog, so when a
            // renewal has dropped this app from the item's grant the user has
            // to ask for it once more, from a refresh that is allowed to ask.
            throw ProviderFetchError.credentialExpired(
                "Claude Code renewed its sign-in, and macOS wants you to approve Limit Counter's access to the new Keychain item. Click Refresh and choose Always Allow."
            )
        }
        if let token = oauthToken, !token.isEmpty {
            // 1) Serve fresh cached snapshot if we hit the endpoint very recently.
            if let cached = context.cache.fresh() {
                print("[ClaudeProvider] Serving cached OAuth snapshot (fresh)")
                // Do not re-store cache hits here. The dashboard can refresh
                // every 15-60s; renewing the cache on read would keep old
                // OAuth meter values alive indefinitely.
                return cached
            }
            if context.cache.isBackingOff() {
                throw ProviderFetchError.rateLimited
            }
            print("[ClaudeProvider] OAuth token found — fetching live quota")
            do {
                return try await fetchOAuthSnapshotAndMerge(
                    context: context,
                    token: token,
                    credentials: credentials,
                    allowKeychainPlanLookup: tokenAllowsKeychainPlanLookup
                )
            } catch let error as ProviderFetchError {
                var effectiveError = error
                if tokenAllowsKeychainRecovery,
                   error.shouldRecoverClaudeOAuthFromKeychain,
                   let recoveredToken = await context.tokenManager.accessTokenAfterOAuthFailure(
                    rejectedToken: token,
                    reason: "OAuth usage fetch failed (\(error.localizedDescription))",
                    readBudget: claudeCodeReadBudget,
                       store: context.keychainStore
                   ) {
                    do {
                        return try await fetchOAuthSnapshotAndMerge(
                            context: context,
                            token: recoveredToken,
                            credentials: credentials,
                            allowKeychainPlanLookup: true
                        )
                    } catch let retryError as ProviderFetchError {
                        print("[ClaudeProvider] Claude Code keychain recovery retry failed (\(retryError.localizedDescription))")
                        effectiveError = retryError
                    }
                }

                if case .invalidCredential = effectiveError {
                    throw ProviderFetchError.credentialExpired(
                        "Claude Code's session for this account expired, and only its CLI renews it. Run `\(context.renewCommand)` (it uses no quota), then refresh manually (the first refresh may ask you to authorize Keychain access)."
                    )
                }
                if let stale = context.cache.staleFallback() {
                    print("[ClaudeProvider] OAuth fetch failure (\(effectiveError)) — serving last successful OAuth snapshot to preserve meters")
                    let events = await eventsForOAuthEnrichment(context: context, credentials: credentials)
                    let agbenchEvents = claudeTaskWraithEvents(account: context.account)
                    return mergeEvents(
                into: stale,
                events: ClaudeHeatmapEventHistory.mergingAGBench(agbenchEvents, into: events)
            )
                }

                if let localSnapshot = await loadLocalSnapshotIfAvailable(
                    context: context,
                    credentials: credentials,
                    context: "OAuth fetch failure (\(effectiveError.localizedDescription))"
                ) {
                    print("[ClaudeProvider] OAuth fetch failed and no cached OAuth snapshot available; falling back to local Claude transcript snapshot")
                    return localSnapshot
                }

                throw effectiveError
            }
        }

        if let stale = context.cache.staleFallback() {
            print("[ClaudeProvider] OAuth token unavailable — serving last successful OAuth snapshot to preserve meters")
            let events = await eventsForOAuthEnrichment(context: context, credentials: credentials)
            let agbenchEvents = claudeTaskWraithEvents(account: context.account)
            return mergeEvents(
                into: stale,
                events: ClaudeHeatmapEventHistory.mergingAGBench(agbenchEvents, into: events)
            )
        }

        // Fall back to local JSONL transcript parsing.
        let localSnapshot = try await loadLocalSnapshot(context: context, credentials: credentials, qos: .userInitiated)
        // Inject AGBench events here too so the local fallback path is
        // symmetric with the OAuth path above.
        let agbenchEvents = claudeTaskWraithEvents(account: context.account)
        guard !agbenchEvents.isEmpty else { return localSnapshot }
        return mergeEvents(
            into: localSnapshot,
            events: ClaudeHeatmapEventHistory.mergingAGBench(agbenchEvents, into: localSnapshot.events)
        )
    }
    func fetchOAuthSnapshotAndMerge(
        context: ClaudeAccountContext,
        token: String,
        credentials: ProviderCredential?,
        allowKeychainPlanLookup: Bool
    ) async throws -> QuotaSnapshot {
        let oauthSnapshot = try await fetchOAuthQuota(
            context: context,
            token: token,
            allowKeychainPlanLookup: allowKeychainPlanLookup
        )
        // Seed the source-aware fallback immediately. Local transcript scans
        // can be slow on large histories and must never make a successful
        // quota response disappear if the coordinator timeout wins the race.
        let immediatelyCached = mergeEvents(
            into: oauthSnapshot,
            events: previousClaudeEvents(account: context.account)
        )
        context.cache.store(immediatelyCached)

        // Augment OAuth quota meters with locally-captured 2-hour buckets so
        // the activity heatmap still shows Claude usage even when the OAuth
        // path has no per-event data.
        let events = await eventsForOAuthEnrichment(context: context, credentials: credentials)
        // Plus AGBench's unified usage.json for any Claude runs driven
        // through TaskWraith. No-op without the bookmark.
        let agbenchEvents = claudeTaskWraithEvents(account: context.account)
        let merged = mergeEvents(
            into: oauthSnapshot,
            events: ClaudeHeatmapEventHistory.mergingAGBench(agbenchEvents, into: events)
        )
        context.cache.store(merged)
        return merged
    }
}
