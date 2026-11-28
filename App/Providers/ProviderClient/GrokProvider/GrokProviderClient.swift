import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - GrokProviderClient

/// Surfaces xAI Grok usage by running the local `grok` CLI against a
/// user-granted `~/.grok` folder and parsing the interactive `/usage` screen.
/// TaskWraith remains an optional activity/bridge fallback, but the weekly
/// quota meter no longer depends on another app writing `grok-usage-snapshot`.
public struct GrokProviderClient: ProviderClient {
    public let providerID: ProviderID = .grok

    public init() {}

    public func fetchSnapshot(credentials: ProviderCredential?) async throws -> QuotaSnapshot {
        let agbenchData = readTaskWraithGrokData()
        var windows: [QuotaWindow] = []
        var balances: [QuotaBalance] = []
        var planName = "Grok"

        if let cliSnapshot = await GrokCLIUsageProbe.fetchSnapshot(credentials: credentials),
           let cliWindow = GrokUsageWindowMapper.quotaWindow(from: cliSnapshot) {
            planName = cliSnapshot.resolvedPlanName
            windows.append(cliWindow)
            balances = GrokUsageWindowMapper.usageCreditBalances(from: cliSnapshot)
        } else if let bridgeSnapshot = agbenchData.snapshot,
                  let bridgeWindow = GrokUsageWindowMapper.quotaWindow(from: bridgeSnapshot) {
            planName = bridgeSnapshot.resolvedPlanName
            windows.append(bridgeWindow)
            balances = GrokUsageWindowMapper.usageCreditBalances(from: bridgeSnapshot)
        }

        if windows.isEmpty && agbenchData.events.isEmpty {
            throw ProviderFetchError.notConfigured
        }

        let snapshot = QuotaSnapshot(
            providerID: .grok,
            displayName: "Grok",
            planName: planName,
            windows: windows,
            stats: [],
            balances: balances,
            signals: [],
            events: agbenchData.events.sorted { $0.timestamp > $1.timestamp },
            fetchState: .success,
            fetchedAt: Date()
        )
        let previous = QuotaSnapshotStore.shared.loadSnapshots().first { $0.accountKey == snapshot.accountKey }
        return GrokSnapshotRetention.preservingReading(in: snapshot, previous: previous)
    }

    private func readTaskWraithGrokData() -> (events: [UsageEvent], snapshot: GrokUsageSnapshot?) {
        guard let scoped = AGBenchBookmarkStore.startAccess() else {
            return ([], nil)
        }
        defer { scoped.stop() }

        let events = AGBenchUsageReader.events(forProviderKey: "grok", rootURL: scoped.url)
        let snapshot = readGrokSnapshot(at: grokSnapshotURL(rootURL: scoped.url))
        return (events, snapshot)
    }

    private func grokSnapshotURL(rootURL: URL) -> URL {
        if rootURL.lastPathComponent == "grok-usage-snapshot.json" {
            return rootURL
        }
        return rootURL.appendingPathComponent("grok-usage-snapshot.json")
    }

    private func readGrokSnapshot(at url: URL) -> GrokUsageSnapshot? {
        guard FileManager.default.fileExists(atPath: url.path),
              let data = try? Data(contentsOf: url) else {
            return nil
        }
        return try? JSONDecoder().decode(GrokUsageSnapshot.self, from: data)
    }
}

