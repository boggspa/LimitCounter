import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif

// MARK: - Kimi Code Provider Client

/// A Kimi Code deployment: where its OAuth tokens are renewed, where its
/// coding API lives, and the CLI credential slot that holds its sign-in.
///
/// Kimi Code 2.1 keeps one sign-in per deployment. The mainland-China service
/// (kimi.com) keeps the original `credentials/kimi-code.json`; any other,
/// including the global kimi.ai service, gets `kimi-code-env-<hash>.json`.
// MARK: - KimiUsageNormalizer

enum KimiUsageNormalizer {
    /// `planName`, from `/me`, wins over any plan the payload names.
    static func snapshot(
        from data: Data,
        fetchedAt: Date = Date(),
        planName: String? = nil
    ) throws -> QuotaSnapshot {
        guard let payload = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw ProviderFetchError.parsingError("Kimi usage response was not a JSON object.")
        }
        return try snapshot(from: payload, fetchedAt: fetchedAt, planName: planName)
    }

    static func snapshot(
        from payload: [String: Any],
        fetchedAt: Date = Date(),
        planName: String? = nil
    ) throws -> QuotaSnapshot {
        // `usages` holds exactly the windows the plan has: Pro and the entry
        // plan get 5h and monthly, Allegretto and Vivace add weekly. The
        // older `limits`/`usage` fields still arrive beside it, but Kimi
        // Code's own `/usage` no longer reads them, so they stand in for a
        // payload without `usages`, and otherwise only correct a `usages`
        // ratio they show to be stale (see `reconcilingStaleRatios`).
        var windows = planWindows(from: payload["usages"])
        if windows.isEmpty {
            windows = legacyWindows(from: payload)
        } else {
            windows = reconcilingStaleRatios(windows, with: payload)
        }

        guard !windows.isEmpty else {
            throw ProviderFetchError.parsingError("Kimi usage response did not contain quota windows.")
        }

        var stats: [QuotaStat] = []
        if let parallel = payload["parallel"] as? [String: Any],
           let parallelLimit = number(parallel["limit"]) {
            stats.append(
                QuotaStat(
                    label: "Parallel Limit",
                    value: parallelLimit,
                    unit: "tasks",
                    subtitle: "Concurrent Kimi Code requests"
                )
            )
        }

        var balances: [QuotaBalance] = []
        if let totalQuota = payload["totalQuota"] as? [String: Any],
           let remaining = number(totalQuota["remaining"]) {
            let limit = number(totalQuota["limit"])
            balances.append(
                QuotaBalance(
                    label: "Total Quota",
                    amount: remaining,
                    unit: "quota",
                    subtitle: limit.map { "\($0.compactString) total membership quota" },
                    resetDate: nil
                )
            )
        }

        return QuotaSnapshot(
            providerID: .kimi,
            displayName: "Kimi Code",
            planName: planName ?? self.planName(from: payload),
            windows: windows,
            stats: stats,
            balances: balances,
            fetchState: .success,
            fetchedAt: fetchedAt
        )
    }


















}


// Legacy CodexImportService kept for backward compatibility
