import Foundation

public enum MockData {

    public static var claudeSnapshot: QuotaSnapshot {
        QuotaSnapshot(
            providerID: .claude,
            displayName: "Claude",
            planName: "Max 5x",
            windows: [
                QuotaWindow(
                    label: "Session",
                    windowKind: .session,
                    used: 0,
                    total: 100,
                    resetDate: Date().addingTimeInterval(1 * 3600 + 18 * 60),
                    unit: "%",
                    subtitle: "Rolling session window"
                ),
                QuotaWindow(
                    label: "Weekly",
                    windowKind: .weekly,
                    used: 65,
                    total: 100,
                    resetDate: Date().addingTimeInterval(29 * 3600 + 18 * 60),
                    unit: "%",
                    subtitle: "Primary weekly quota"
                )
            ],
            stats: [
                QuotaStat(label: "24H Tokens", value: 142_000, unit: "tok"),
                QuotaStat(label: "7D Tokens", value: 921_000, unit: "tok"),
                QuotaStat(label: "30D Tokens", value: 3_400_000, unit: "tok")
            ],
            events: (0..<10).map { i in
                UsageEvent(timestamp: Date().addingTimeInterval(-Double(i) * 3600), tokens: 1000, model: "Claude 3.5 Sonnet")
            },
            fetchState: .success
        )
    }

    public static var codexSnapshot: QuotaSnapshot {
        QuotaSnapshot(
            providerID: .openai,
            displayName: "Codex",
            planName: "Plus",
            windows: [
                QuotaWindow(
                    label: "Weekly",
                    windowKind: .weekly,
                    used: 90,
                    total: 100,
                    resetDate: Date().addingTimeInterval(3 * 3600 + 8 * 60),
                    unit: "%",
                    subtitle: "Rolling weekly allowance"
                ),
                QuotaWindow(
                    label: "GPT-5.3-Codex-Spark Weekly",
                    windowKind: .weekly,
                    used: 18,
                    total: 100,
                    resetDate: Date().addingTimeInterval(2 * 3600 + 22 * 60),
                    unit: "%",
                    subtitle: "7-day usage limit"
                )
            ],
            signals: [
                QuotaSignal(
                    kind: .unexpectedRecovery,
                    title: "Usage window appears refreshed early",
                    message: "Session fell from 82% to 6% about 1h 40m earlier than the prior reset estimate.",
                    severity: .info,
                    confidence: 0.79,
                    windowLabel: "Session",
                    detectedAt: Date().addingTimeInterval(-18 * 60)
                )
            ],
            events: (0..<5).map { i in
                UsageEvent(timestamp: Date().addingTimeInterval(-Double(i) * 7200), tokens: 500, model: "Codex")
            },
            fetchState: .success
        )
    }

    public static var codexTelemetrySnapshot: QuotaSnapshot {
        QuotaSnapshot(
            providerID: .codexTelemetry,
            displayName: "Codex Telemetry",
            planName: "Local logs",
            windows: [
                QuotaWindow(
                    label: "Session Events",
                    windowKind: .session,
                    used: 184,
                    total: nil,
                    resetDate: nil,
                    unit: "events",
                    subtitle: "Most recent 5 hours"
                ),
                QuotaWindow(
                    label: "Weekly Events",
                    windowKind: .weekly,
                    used: 1_322,
                    total: nil,
                    resetDate: nil,
                    unit: "events",
                    subtitle: "Last 7 days"
                )
            ],
            stats: [
                QuotaStat(label: "24H Prompts", value: 41, unit: "msg"),
                QuotaStat(label: "24H Responses", value: 39, unit: "msg"),
                QuotaStat(label: "24H Tool Calls", value: 18, unit: "calls"),
                QuotaStat(label: "24H Tokens", value: 98_240, unit: "tok"),
                QuotaStat(label: "Conversations", value: 11, unit: "threads")
            ],
            fetchState: .success
        )
    }

    public static var openAIAPISnapshot: QuotaSnapshot {
        let calendar = Calendar.current
        let now = Date()
        let dayStart = calendar.startOfDay(for: now)
        let buckets = (0..<18).flatMap { offset -> [UsageAnalyticsBucket] in
            let date = calendar.date(byAdding: .day, value: -offset, to: dayStart) ?? dayStart
            let next = calendar.date(byAdding: .day, value: 1, to: date) ?? date.addingTimeInterval(86_400)
            let base = Double((offset % 6) + 2)
            return [
                UsageAnalyticsBucket(
                    startDate: date,
                    endDate: next,
                    model: "gpt-5.5",
                    projectID: "proj_demo",
                    inputTokens: base * 72_000,
                    outputTokens: base * 18_000,
                    cachedInputTokens: base * 24_000,
                    requests: base * 36,
                    source: .officialAPI
                ),
                UsageAnalyticsBucket(
                    startDate: date,
                    endDate: next,
                    model: "gpt-5.4-mini",
                    projectID: "proj_demo",
                    inputTokens: base * 18_000,
                    outputTokens: base * 9_000,
                    requests: base * 22,
                    source: .officialAPI
                ),
                UsageAnalyticsBucket(
                    startDate: date,
                    endDate: next,
                    projectID: "proj_demo",
                    costUSD: base * 1.37,
                    source: .officialAPI,
                    note: "Cost"
                )
            ]
        }

        return QuotaSnapshot(
            providerID: .openaiAPI,
            displayName: "OpenAI API",
            planName: "gpt-5.5",
            windows: [
                QuotaWindow(
                    label: "Requests / Day",
                    windowKind: .daily,
                    used: 1_240,
                    total: 10_000,
                    resetDate: calendar.date(byAdding: .day, value: 1, to: dayStart),
                    unit: "req",
                    subtitle: "gpt-5.5 - Project proj_demo"
                )
            ],
            stats: [
                QuotaStat(label: "Today Tokens", value: 312_000, unit: "tok", subtitle: "Official usage API"),
                QuotaStat(label: "30D Cost", value: 86.42, unit: "$", subtitle: "Official costs API")
            ],
            analyticsBuckets: buckets,
            fetchState: .success
        )
    }








}
