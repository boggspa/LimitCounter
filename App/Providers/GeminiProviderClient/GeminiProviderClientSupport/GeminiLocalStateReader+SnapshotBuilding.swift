import Foundation

/// Reads local Gemini CLI history and metadata from the user's machine.
/// This is a no-API, user-controlled source that turns session files into
/// normalized usage snapshots.
///
/// Request Quotas (based on Gemini CLI documentation):
/// - OAuth Personal (Google account): 1,000 requests/day
/// - API Key (free tier): 250 requests/day (Flash model only)
/// - Vertex AI Express: varies by account

// MARK: - GeminiLocalStateReader (extension)

extension GeminiLocalStateReader {
    func loadSnapshotUncached(rootURL: URL, credentials: ProviderCredential?, latestFileDate: Date) throws -> QuotaSnapshot {
        guard fileManager.fileExists(atPath: rootURL.path) else {
            throw ProviderFetchError.notConfigured
        }

        let metadata = loadMetadata(rootURL: rootURL)
        let limitPreset = resolvedGeminiLimitPreset(from: credentials)
        let limitProfile = resolvedGeminiLimitProfile(
            for: limitPreset,
            authType: metadata.authType,
            activeEmail: metadata.activeEmail
        )

        let now = Date()
        let dayStart = now.addingTimeInterval(-24 * 60 * 60)
        let weekStart = now.addingTimeInterval(-7 * 24 * 60 * 60)
        let monthStart = now.addingTimeInterval(-30 * 24 * 60 * 60)

        var totalInput: Double = 0
        var totalOutput: Double = 0
        var totalThoughts: Double = 0
        var totalCached: Double = 0

        var dayInput: Double = 0
        var dayOutput: Double = 0
        var weekInput: Double = 0
        var weekOutput: Double = 0
        var monthInput: Double = 0
        var monthOutput: Double = 0

        var latestSessionDate = Date.distantPast

        var conversationCount = 0
        var latestActivity = Date.distantPast

        // Request counting for quota meters
        var dailyRequests: Double = 0
        var weeklyRequests: Double = 0
        var totalRequests: Double = 0
        var oldestDailyRequestAt: Date?
        var oldestWeeklyRequestAt: Date?

        // Per-model quota tracking from error messages
        var modelQuotas: [String: ModelQuotaInfo] = [:]
        var events: [UsageEvent] = []

        // Gemini CLI stores active session history in tmp/<project>/chats/
        let tmpRoot = rootURL.appendingPathComponent("tmp")

        if fileManager.fileExists(atPath: tmpRoot.path) {
            let projectDirs = (try? fileManager.contentsOfDirectory(at: tmpRoot, includingPropertiesForKeys: nil)) ?? []

            for projectDir in projectDirs {
                let chatsDir = projectDir.appendingPathComponent("chats")
                guard fileManager.fileExists(atPath: chatsDir.path) else { continue }

                let sessionFiles = (try? fileManager.contentsOfDirectory(at: chatsDir, includingPropertiesForKeys: [.contentModificationDateKey])) ?? []

                for fileURL in sessionFiles where Self.isGeminiSessionFile(fileURL) {
                    guard let session = parseGeminiSessionFile(at: fileURL) else {
                        continue
                    }

                    conversationCount += 1
                    let fileDate = (try? fileURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate) ?? .distantPast

                    if fileDate > latestSessionDate {
                        latestSessionDate = fileDate
                    }

                    // Parse per-model quota errors from messages
                    // First, build a timeline of models used in this session
                    var modelTimeline: [(timestamp: Date, model: String)] = []
                    for message in session.messages {
                        if let modelName = message.model, let timestamp = message.timestamp {
                            modelTimeline.append((timestamp: timestamp, model: modelName))
                        }
                    }

                    for message in session.messages {
                        guard let timestamp = message.timestamp else {
                            continue
                        }

                        if timestamp > latestActivity {
                            latestActivity = timestamp
                        }

                        // Each message in a Gemini session file includes tokens for that specific turn.
                        // We must accumulate tokens from all turns to get the total API usage.
                        if let tokens = message.tokens {
                            totalInput += tokens.input
                            totalOutput += tokens.output
                            totalThoughts += tokens.thoughts ?? 0
                            totalCached += tokens.cached ?? 0

                            events.append(UsageEvent(
                                timestamp: timestamp,
                                tokens: tokens.input + tokens.output,
                                model: message.model,
                                type: .message
                            ))

                            if timestamp >= dayStart {
                                dayInput += tokens.input
                                dayOutput += tokens.output
                            }
                            if timestamp >= weekStart {
                                weekInput += tokens.input
                                weekOutput += tokens.output
                            }
                            if timestamp >= monthStart {
                                monthInput += tokens.input
                                monthOutput += tokens.output
                            }
                        }

                        if message.type == "gemini", let modelName = message.model {
                            let displayModel = formatModelName(modelName)
                            recordRequest(
                                at: timestamp,
                                modelName: displayModel,
                                dayStart: dayStart,
                                weekStart: weekStart,
                                modelQuotas: &modelQuotas,
                                totalRequests: &totalRequests,
                                dailyRequests: &dailyRequests,
                                weeklyRequests: &weeklyRequests,
                                oldestDailyRequestAt: &oldestDailyRequestAt,
                                oldestWeeklyRequestAt: &oldestWeeklyRequestAt
                            )
                        }

                        // Check for quota errors
                        guard let content = message.content else { continue }
                        if message.type == "error", let resetInfo = parseQuotaReset(from: content, referenceDate: timestamp) {
                                let resolvedModel = message.model
                                    ?? findMostRecentModel(before: timestamp, in: modelTimeline)
                                    ?? metadata.defaultModel
                                    ?? "unknown"
                                let displayModel = formatModelName(resolvedModel)
                                recordRequest(
                                    at: timestamp,
                                    modelName: displayModel,
                                    dayStart: dayStart,
                                    weekStart: weekStart,
                                    modelQuotas: &modelQuotas,
                                    totalRequests: &totalRequests,
                                    dailyRequests: &dailyRequests,
                                    weeklyRequests: &weeklyRequests,
                                    oldestDailyRequestAt: &oldestDailyRequestAt,
                                    oldestWeeklyRequestAt: &oldestWeeklyRequestAt
                                )
                                let existingInfo = modelQuotas[displayModel] ?? ModelQuotaInfo(modelName: displayModel)
                                var updatedInfo = existingInfo

                                if let existingReset = updatedInfo.resetDate {
                                    updatedInfo.resetDate = max(existingReset, resetInfo.resetDate)
                                } else {
                                    updatedInfo.resetDate = resetInfo.resetDate
                                }
                                updatedInfo.isExhausted = resetInfo.isExhausted
                                updatedInfo.errorCount += 1
                                if updatedInfo.firstErrorDate == nil {
                                    updatedInfo.firstErrorDate = timestamp
                                }
                                modelQuotas[displayModel] = updatedInfo
                        }
                    }
                }
            }
        }

        print("[GeminiProvider] Final counts: conversations=\(conversationCount), totalInput=\(totalInput), totalRequests=\(totalRequests), modelQuotas=\(modelQuotas.count)")

        guard conversationCount > 0 || totalInput > 0 || !modelQuotas.isEmpty else {
            throw ProviderFetchError.notConfigured
        }

        // Apply CLI-sourced authoritative quota data if available
        let dailyLimit = cliQuota?.dailyLimit ?? limitProfile.dailyRequestLimit
        let remainingRequests = cliQuota?.remainingRequests
        let authoritativeResetDate = cliQuota?.resetDate

        var windows: [QuotaWindow] = []

        let targetModels = ["Flash", "Flash Lite", "Pro"]
        var processedModels = Set<String>()

        for targetModel in targetModels {
            let info = modelQuotas[targetModel] ?? ModelQuotaInfo(modelName: targetModel)
            processedModels.insert(targetModel)

            let perModelLimit = limitProfile.modelRequestLimit(for: targetModel)
            let modelResetDate = info.isExhausted
                ? (info.resetDate ?? rollingResetDate(from: info.oldestDailyRequestAt ?? Date(), duration: 24 * 60 * 60))
                : rollingResetDate(from: info.oldestDailyRequestAt ?? Date(), duration: 24 * 60 * 60)

            windows.append(QuotaWindow(
                label: targetModel,
                windowKind: .custom,
                used: info.dailyRequests,
                total: perModelLimit,
                resetDate: modelResetDate,
                unit: "req",
                subtitle: nil
            ))
        }

        // Add any other models we saw
        let otherModels = modelQuotas.values.filter {
            !processedModels.contains($0.modelName)
            && ($0.dailyRequests > 0 || $0.weeklyRequests > 0 || $0.isExhausted)
        }.sorted {
            if $0.isExhausted != $1.isExhausted { return $0.isExhausted && !$1.isExhausted }
            return $0.modelName < $1.modelName
        }

        for info in otherModels {
            let perModelLimit = limitProfile.modelRequestLimit(for: info.modelName)
            let modelResetDate = info.isExhausted
                ? (info.resetDate ?? rollingResetDate(from: info.oldestDailyRequestAt ?? Date(), duration: 24 * 60 * 60))
                : rollingResetDate(from: info.oldestDailyRequestAt ?? Date(), duration: 24 * 60 * 60)

            windows.append(QuotaWindow(
                label: info.modelName,
                windowKind: .custom,
                used: info.dailyRequests,
                total: perModelLimit,
                resetDate: modelResetDate,
                unit: "req",
                subtitle: nil
            ))
        }

        // Used vs Remaining adjustment: If we have authoritative "remaining",
        // we can calculate a more accurate "used" if our local counting is behind.
        let correctedDailyUsed: Double
        if let remaining = remainingRequests, dailyLimit > 0 {
            correctedDailyUsed = max(dailyRequests, dailyLimit - remaining)
        } else {
            correctedDailyUsed = dailyRequests
        }

        // Always show generic daily/weekly request windows
        windows.append(contentsOf: [
            QuotaWindow(
                label: "Daily Requests",
                windowKind: .daily,
                used: correctedDailyUsed,
                total: dailyLimit,
                resetDate: authoritativeResetDate ?? rollingResetDate(from: oldestDailyRequestAt, duration: 24 * 60 * 60),
                unit: "req",
                subtitle: cliQuota != nil ? "Auth. CLI Data" : nil
            ),
            QuotaWindow(
                label: "Weekly Requests",
                windowKind: .weekly,
                used: weeklyRequests,
                total: limitProfile.weeklyRequestLimit,
                resetDate: rollingResetDate(from: oldestWeeklyRequestAt, duration: 7 * 24 * 60 * 60),
                unit: "req",
                subtitle: nil
            )
        ])

        var stats = [
            QuotaStat(label: "24H Tokens", value: dayInput + dayOutput, unit: "tok"),
            QuotaStat(label: "7D Tokens", value: weekInput + weekOutput, unit: "tok"),
            QuotaStat(label: "30D Tokens", value: monthInput + monthOutput, unit: "tok"),
            QuotaStat(label: "Total Input", value: totalInput, unit: "tok"),
            QuotaStat(label: "Total Output", value: totalOutput, unit: "tok")
        ]

        if totalThoughts > 0 {
            stats.append(QuotaStat(label: "Thinking Tokens", value: totalThoughts, unit: "tok"))
        }

        if totalCached > 0 {
            stats.append(QuotaStat(label: "Cached Tokens", value: totalCached, unit: "tok"))
        }

        stats.append(QuotaStat(label: "Sessions", value: Double(conversationCount), unit: "chats"))
        stats.append(QuotaStat(label: "24H Requests", value: correctedDailyUsed, unit: "req"))
        stats.append(QuotaStat(label: "Total Requests", value: totalRequests, unit: "req"))

        // Add per-model stats if available
        if !modelQuotas.isEmpty {
            for (modelName, quotaInfo) in modelQuotas {
                let displayName = formatModelName(modelName)
                stats.append(QuotaStat(
                    label: "\(displayName) Status",
                    value: Double(quotaInfo.errorCount),
                    unit: quotaInfo.isExhausted ? "errors" : "ok"
                ))
            }
        }

        var signals: [QuotaSignal] = []
        if let email = metadata.activeEmail {
            signals.append(
                QuotaSignal(
                    kind: .unexpectedRecovery,
                    title: "Active Google Account",
                    // Not the address. `QuotaSignal` is not a local-only type:
                    // it rides inside `QuotaSnapshot.signals` into the App Group
                    // cache the widget reads and into the CloudKit payload, so an
                    // email interpolated here left the machine. What actually
                    // changes the user's expectations is which ceiling set
                    // applies, and the workspace test already derives that from
                    // the address without repeating it.
                    message: isLikelyWorkspaceEmail(email)
                        ? "Using a Gemini CLI session signed in to a Google Workspace account, so Workspace ceilings apply."
                        : "Using a Gemini CLI session signed in to a personal Google account, so Google Account ceilings apply.",
                    severity: .info,
                    detectedAt: now
                )
            )
        }

        // Add signals for exhausted models
        for (modelName, quotaInfo) in modelQuotas where quotaInfo.isExhausted {
            let displayName = formatModelName(modelName)
            signals.append(
                QuotaSignal(
                    kind: .unexpectedRecovery,
                    title: "\(displayName) Quota Exhausted",
                    message: "\(displayName) model quota has been reached. Usage will be limited until reset.",
                    severity: .warning,
                    windowLabel: displayName,
                    detectedAt: quotaInfo.firstErrorDate ?? now
                )
            )
        }

        // Determine plan name based on auth type and email
        let planName: String
        switch metadata.authType {
        case "oauth-personal", "oauth":
            planName = isLikelyWorkspaceEmail(metadata.activeEmail) ? "Google Workspace" : "Google Account"
        case "api-key":
            planName = "API Key (Free)"
        case "vertex-express":
            planName = "Vertex Express"
        default:
            planName = metadata.authType != nil ? "Personal" : "Local"
        }

        // AGBench's unified `usage.json` records every run including
        // Gemini CLI invocations. Merging them in lets the heatmap
        // reflect TaskWraith-driven activity even where the local CLI
        // session file might be incomplete.
        let agbenchEvents = AGBenchUsageReader.loadEvents(forProviderKey: "gemini")
        let combinedEvents = events + agbenchEvents

        // Collapse per-message events to 2-hour heatmap buckets — same
        // shape Claude and Kimi use. The previous `prefix(1000)` cap let
        // dense recent days monopolize the quota and silently discarded
        // older April activity from the heatmap, even though those events
        // were parsed from disk. Bucketing caps at 12 buckets/day × 30 days
        // = 360 events max, comfortably representing the full window
        // without truncation.
        let bucketedEvents = bucketGeminiHeatmapEvents(from: combinedEvents, now: now)

        return QuotaSnapshot(
            providerID: .gemini,
            displayName: "Gemini CLI",
            planName: planName,
            windows: windows,
            stats: stats,
            balances: [],
            signals: signals,
            events: bucketedEvents,
            fetchState: .success,
            fetchedAt: latestActivity > .distantPast ? latestActivity : now
        )
    }
}
