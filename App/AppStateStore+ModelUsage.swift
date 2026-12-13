import Combine
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#endif



@MainActor

// MARK: - AppStateStore (extension)

extension AppStateStore {
    /// The provider credential whose existing folder grant a history source reads.
    /// Nil for TaskWraith, whose data folder has its own shared grant.
    static func modelUsageGrantProvider(_ source: LocalModelUsageSource) -> ProviderID? {
        switch source {
        case .codex: return .codexTelemetry
        case .claude: return .claude
        case .taskwraith: return nil
        case .antigravity: return .antigravity
        case .grok: return .grok
        case .gemini: return .gemini
        case .kimi: return .kimi
        case .mistral: return .mistral
        }
    }
    /// Every account whose folder a history source reads: the primary grant first, then
    /// each secondary account. A second Codex account is a CODEX_HOME grant on the Codex
    /// provider, because telemetry itself has only the one account.
    static func modelUsageAccounts(primaryGrant provider: ProviderID) -> [ProviderAccountKey] {
        let accountProvider: ProviderID = provider == .codexTelemetry ? .openai : provider
        return [.primary(provider)] + ProviderAccountRegistry.shared.keys(for: accountProvider).filter { !$0.isPrimary }
    }
    /// Runs independently of quota refresh, so a first historical backfill cannot
    /// block the menu bar or short-window meters. A second refresh reuses the task.
    func refreshModelUsage(reads: KeychainService.RefreshReads? = nil) {
        guard modelUsageTask == nil else { return }
        modelUsageTask = Task { @MainActor in
            defer { modelUsageTask = nil; isIndexingModelUsage = false }
            isIndexingModelUsage = true
            if modelUsageSyncError != nil { modelUsageSyncError = nil }
            #if os(macOS)
            var roots: [LocalModelUsageSource: [URL]] = [:]
            var opened: [URL] = []
            var releases: [() -> Void] = []
            var hubAccounts: [ProviderHubAccount] = []
            var unavailable = false
            defer {
                for url in opened { url.stopAccessingSecurityScopedResource() }
                for release in releases { release() }
            }
            for source in LocalModelUsageSource.allCases {
                guard let provider = Self.modelUsageGrantProvider(source) else {
                    // TaskWraith's data folder has one shared grant rather than a provider credential.
                    if source == .taskwraith, let scoped = AGBenchBookmarkStore.startAccess() {
                        releases.append(scoped.stop)
                        roots[source] = [scoped.url]
                    }
                    continue
                }
                for account in Self.modelUsageAccounts(primaryGrant: provider) {
                    let result = reads?.lookup(account) ?? analyticsKeychain.lookup(account, interactive: true)
                    guard case .value(let stored) = result else {
                        unavailable = true
                        continue
                    }
                    guard let credential = stored else { continue }
                    let bookmark = credential.bookmarkData ?? credential.extraFields?["bookmarkData"].flatMap { Data(base64Encoded: $0) }
                    if let bookmark {
                        var stale = false
                        if let url = try? URL(resolvingBookmarkData: bookmark, options: .withSecurityScope,
                            relativeTo: nil, bookmarkDataIsStale: &stale) {
                            if url.startAccessingSecurityScopedResource() { opened.append(url) }
                            roots[source, default: []].append(url)
                            // Provider Hub names a folder account by the digest of its folder,
                            // so the same grant identifies the same account in both apps.
                            hubAccounts.append(ProviderHubAccount(key: account,
                                label: ProviderAccountRegistry.shared.label(for: account) ?? account.slot,
                                folderSHA256: ProviderHubUsageReader.folderDigest(url)))
                        }
                    } else if let path = credential.customEndpoint, path.hasPrefix("/") {
                        // This path was explicitly saved in provider setup. No home-directory search.
                        let url = URL(fileURLWithPath: path)
                        roots[source, default: []].append(url)
                        hubAccounts.append(ProviderHubAccount(key: account,
                            label: ProviderAccountRegistry.shared.label(for: account) ?? account.slot,
                            folderSHA256: ProviderHubUsageReader.folderDigest(url)))
                    }
                }
            }
            // The Gemini quota grant sometimes covers the whole .gemini directory.
            // An antigravity-cli-only grant cannot read its desktop sibling.
            let sharedGeminiRoots = (roots[.gemini] ?? []).filter { $0.lastPathComponent == ".gemini" }
            roots[.antigravity, default: []].append(contentsOf: sharedGeminiRoots)
            for folder in LocalActivityFolder.allCases {
                if let url = folder.startAccess() {
                    opened.append(url)
                    roots[folder.source, default: []].append(url)
                }
            }
            roots = roots.filter { !$0.value.isEmpty }
            // Keep Hub's existing attribution until we can resolve the account
            // map again. A locked account must not move its usage to the primary.
            var hubFolder: URL?
            if !unavailable, let scoped = ProviderHubBookmarkStore.startAccess() {
                releases.append(scoped.stop)
                hubFolder = scoped.url
            }
            guard !roots.isEmpty || hubFolder != nil else {
                modelUsageStatus = unavailable ? "Keychain access is unavailable. Refresh to retry."
                    : "Connect a provider folder in setup, or choose a local activity folder in Settings to index token history."
                return
            }
            do {
                let archive = try await ModelUsageLogScanner.shared.scan(accountRoots: roots, hubFolder: hubFolder,
                    hubAccounts: hubAccounts) { message in
                    await MainActor.run { [weak self] in self?.modelUsageStatus = message }
                }
                let status = unavailable ? "Some accounts are locked. Showing their saved history." : nil
                if modelUsageStatus != status { modelUsageStatus = status }
                if modelUsage != archive {
                    modelUsage = archive
                    hasPublishedCurrentModelUsage = false
                }
                // Retry after launch or a failed upload. Once both formats have
                // succeeded, an unchanged scan needs no encoding or compression.
                guard !hasPublishedCurrentModelUsage else { return }
                do {
                    try await cloudSync.publishModelUsage(archive)
                    hasPublishedCurrentModelUsage = true
                }
                catch { modelUsageSyncError = "History is saved on this Mac. iCloud analytics sync is unavailable; refresh to retry." }
            } catch {
                modelUsageStatus = "History indexing could not finish. Cached history is still available; refresh to retry."
            }
            #else
            do {
                // The analytics subscription is independent of existing quota alerts.
                try? await cloudSync.ensureModelUsageSubscription()
                if let remote = try await cloudSync.fetchModelUsage() {
                    if remote.generatedAt >= modelUsage.generatedAt {
                        try ModelUsageArchiveStore.save(remote)
                        modelUsage = remote
                    }
                    modelUsageStatus = nil
                } else { modelUsageStatus = "Open Limit Counter on your Mac to collect and sync model history." }
            } catch {
                modelUsageSyncError = "iCloud analytics is unavailable. Showing the last saved history."
            }
            #endif
        }
    }
}
