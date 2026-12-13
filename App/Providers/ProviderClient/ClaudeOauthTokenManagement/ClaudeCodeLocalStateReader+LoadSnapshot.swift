import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - ClaudeCodeLocalStateReader

extension ClaudeCodeLocalStateReader {

    func loadSnapshot(rootURL: URL) throws -> QuotaSnapshot {
        let projectsRoot = rootURL.appendingPathComponent("projects")
        let rootExists = fileManager.fileExists(atPath: rootURL.path)
        let projectsExists = fileManager.fileExists(atPath: projectsRoot.path)
        guard rootExists || projectsExists else {
            throw ProviderFetchError.notConfigured
        }

        let transcriptRoot = projectsExists ? projectsRoot : rootURL
        let transcriptInfos = autoreleasepool { discoverTranscriptURLs(in: transcriptRoot) }
        guard !transcriptInfos.isEmpty else {
            throw ProviderFetchError.notConfigured
        }

        let now = Date()
        let dayStart = now.addingTimeInterval(-24 * 60 * 60)
        let weekStart = now.addingTimeInterval(-7 * 24 * 60 * 60)
        let monthStart = now.addingTimeInterval(-30 * 24 * 60 * 60)
        var heatmap = ClaudeHeatmapEventBucketer(now: now)
        let recentTranscriptInfos = transcriptInfos.filter { $0.modificationDate >= heatmap.horizon }
        let eligibleInfos = recentTranscriptInfos.isEmpty ? [transcriptInfos[0]] : recentTranscriptInfos
        let scanInfos = plannedTranscriptScan(from: eligibleInfos)
        let byteBudget = Self.maxTranscriptBytesPerFile.map { "max \($0 / 1024) KB each" } ?? "whole file"
        print(
            "[ClaudeProvider] Scanning \(scanInfos.count) of \(eligibleInfos.count) eligible transcripts "
                + "(\(byteBudget))"
        )

        var latestSessionDate = Date.distantPast
        var currentSessionTokens: Double?
        var dayTokens: Double = 0
        var weekTokens: Double = 0
        var monthTokens: Double = 0
        var latestActivity = Date.distantPast
        let metadata = autoreleasepool { loadMetadata(rootURL: rootURL) }

        // Resuming or forking a chat rewrites the whole prior transcript into a
        // new file, so the same API call legitimately appears in several of
        // them. Per-file dedupe cannot see that; this can. It matters more now
        // that the scan covers every transcript rather than a recent subset.
        var seenCallsAcrossTranscripts = Set<String>()

        // Bounded to the transcripts actually in the scan window; chats that
        // rotate out of it stop being looked up.
        let canonicalPath = try? transcriptRoot.resourceValues(forKeys: [.canonicalPathKey]).canonicalPath
        TelemetryParseCache.shared.prune(
            provider: Self.parseCacheProvider,
            keepingNewest: max(scanInfos.count * 2, 512),
            under: canonicalPath.map { URL(fileURLWithPath: $0, isDirectory: true) } ?? transcriptRoot
        )

        for transcriptInfo in scanInfos {
            autoreleasepool {
                guard let records = try? readUsageRecords(from: transcriptInfo.url) else { return }
                var transcriptTokens = 0.0
                for record in records {
                    if let identity = record.callIdentity, !seenCallsAcrossTranscripts.insert(identity).inserted {
                        continue
                    }
                    transcriptTokens += record.tokens
                    latestActivity = max(latestActivity, record.timestamp)
                    heatmap.add(timestamp: record.timestamp, tokens: record.tokens)
                    if record.timestamp >= dayStart { dayTokens += record.tokens }
                    if record.timestamp >= weekStart { weekTokens += record.tokens }
                    if record.timestamp >= monthStart { monthTokens += record.tokens }
                }
                if transcriptTokens > 0, transcriptInfo.modificationDate > latestSessionDate {
                    latestSessionDate = transcriptInfo.modificationDate
                    currentSessionTokens = transcriptTokens
                }
            }
        }

        // No-op unless this scan parsed a transcript it hadn't seen before.
        TelemetryParseCache.shared.persist()

        guard let currentSessionTokens else {
            throw ProviderFetchError.notConfigured
        }

        let windows = [
            QuotaWindow(
                label: "Session",
                windowKind: .session,
                used: currentSessionTokens,
                total: nil,
                resetDate: nil,
                unit: "tok",
                subtitle: "Local Claude Code transcript"
            ),
            QuotaWindow(
                label: "Weekly",
                windowKind: .weekly,
                used: weekTokens,
                total: nil,
                resetDate: nil,
                unit: "tok",
                subtitle: "Aggregated local Claude Code usage"
            )
        ]

        var stats = [
            QuotaStat(label: "24H Tokens", value: dayTokens, unit: "tok"),
            QuotaStat(label: "7D Tokens", value: weekTokens, unit: "tok"),
            QuotaStat(label: "30D Tokens", value: monthTokens, unit: "tok")
        ]
        var signals: [QuotaSignal] = []

        if let metadata {
            if let firstStartTime = metadata.firstStartTime {
                let ageDays = max(0, now.timeIntervalSince(firstStartTime) / 86_400)
                stats.append(
                    QuotaStat(
                        label: "Claude Install Age",
                        value: ageDays,
                        unit: "days",
                        subtitle: "Since local Claude setup was first recorded"
                    )
                )
            }

            if let projectCount = metadata.projectCount {
                stats.append(
                    QuotaStat(
                        label: "Tracked Projects",
                        value: Double(projectCount),
                        unit: "projects",
                        subtitle: "Projects remembered in local Claude config"
                    )
                )
            }

            if let trustedProjectCount = metadata.trustedProjectCount {
                stats.append(
                    QuotaStat(
                        label: "Trusted Projects",
                        value: Double(trustedProjectCount),
                        unit: "projects",
                        subtitle: "Projects with trust already granted"
                    )
                )
            }

            if let mcpContextCount = metadata.mcpContextCount {
                stats.append(
                    QuotaStat(
                        label: "MCP Context URIs",
                        value: Double(mcpContextCount),
                        unit: "uris",
                        subtitle: "Context URIs cached across Claude projects"
                    )
                )
            }

            if let enabledMCPServerCount = metadata.enabledMCPServerCount {
                stats.append(
                    QuotaStat(
                        label: "Enabled MCP Servers",
                        value: Double(enabledMCPServerCount),
                        unit: "servers",
                        subtitle: "Locally enabled project MCP entries"
                    )
                )
            }

            if let planDocumentCount = metadata.planDocumentCount {
                stats.append(
                    QuotaStat(
                        label: "Saved Plans",
                        value: Double(planDocumentCount),
                        unit: "docs",
                        subtitle: "Markdown planning docs under `.claude/plans`"
                    )
                )
            }

            if let backupCount = metadata.backupCount {
                stats.append(
                    QuotaStat(
                        label: "Config Backups",
                        value: Double(backupCount),
                        unit: "files",
                        subtitle: "Backups of local Claude config"
                    )
                )
            }

            if let userID = metadata.userID, !userID.isEmpty {
                signals.append(
                    QuotaSignal(
                        kind: .unexpectedRecovery,
                        title: "Local Claude profile detected",
                        message: "Using local Claude profile ID \(userID.prefix(8))... from the user-controlled config on disk.",
                        severity: .info,
                        detectedAt: now
                    )
                )
            }

            if let disabledReason = metadata.cachedExtraUsageDisabledReason, !disabledReason.isEmpty {
                signals.append(
                    QuotaSignal(
                        kind: .unexpectedRecovery,
                        title: "Extra usage currently disabled",
                        message: "Claude's local config reports the cached reason `\(disabledReason)`.",
                        severity: .info,
                        detectedAt: now
                    )
                )
            }
        }

        let planName = rootURL.lastPathComponent.isEmpty ? "Claude Code" : "Claude Code"
        let fetchedAt = latestActivity > .distantPast ? latestActivity : now

        return QuotaSnapshot(
            providerID: .claude,
            displayName: "Claude Code",
            planName: planName,
            windows: windows,
            stats: stats,
            signals: signals,
            events: heatmap.events,
            fetchState: .success,
            fetchedAt: fetchedAt
        )
    }
}
