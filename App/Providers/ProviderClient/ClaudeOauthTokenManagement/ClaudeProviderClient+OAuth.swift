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
    func subscriptionSnapshotWithinBudget(
        credentials: ProviderCredential?, account: ProviderAccountKey, userInitiated: Bool
    ) async -> Result<QuotaSnapshot, Error> {
        await withCheckedContinuation { continuation in
            let state = ClaudeTimeoutRaceState<Result<QuotaSnapshot, Error>>(continuation)
            let fetchTask = Task {
                do {
                    let snapshot: QuotaSnapshot
                    if let subscriptionFetcher {
                        snapshot = try await subscriptionFetcher(credentials, account, userInitiated)
                    } else {
                        snapshot = try await fetchAccountSnapshot(credentials: credentials, account: account, userInitiated: userInitiated)
                    }
                    _ = state.resume(with: .success(snapshot))
                } catch {
                    _ = state.resume(with: .failure(error))
                }
            }
            Task {
                try? await Task.sleep(nanoseconds: UInt64(max(0, subscriptionWaitSeconds) * 1_000_000_000))
                if state.resume(with: .failure(ProviderFetchError.networkError(underlying: URLError(.timedOut)))) {
                    fetchTask.cancel()
                }
            }
        }
    }
}
