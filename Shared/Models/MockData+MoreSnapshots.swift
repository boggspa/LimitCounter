import Foundation

extension MockData {

    public static var chatgptSnapshot: QuotaSnapshot {
        QuotaSnapshot(
            providerID: .chatgpt,
            displayName: "ChatGPT",
            planName: "Plus",
            windows: [
                QuotaWindow(
                    label: "24H Active Chats",
                    windowKind: .daily,
                    used: 4,
                    total: nil,
                    resetDate: nil,
                    unit: "chats",
                    subtitle: "Local desktop conversation caches updated in the last 24 hours"
                ),
                QuotaWindow(
                    label: "7D Active Chats",
                    windowKind: .weekly,
                    used: 18,
                    total: nil,
                    resetDate: nil,
                    unit: "chats",
                    subtitle: "Chats updated in the last 7 days"
                ),
                QuotaWindow(
                    label: "30D Active Chats",
                    windowKind: .monthly,
                    used: 53,
                    total: nil,
                    resetDate: nil,
                    unit: "chats",
                    subtitle: "Chats updated in the last 30 days"
                )
            ],
            stats: [
                QuotaStat(label: "Total Chats", value: 81, unit: "chats"),
                QuotaStat(label: "Drafts", value: 6, unit: "drafts"),
                QuotaStat(label: "Projects", value: 2, unit: "projects"),
                QuotaStat(label: "Project Chats", value: 2, unit: "chats"),
                QuotaStat(label: "Local Sends", value: 20, unit: "msg"),
                QuotaStat(label: "Voice Sessions", value: 11, unit: "sessions")
            ],
            fetchState: .success
        )
    }
    public static var devinSnapshot: QuotaSnapshot {
        QuotaSnapshot(
            providerID: .devin,
            displayName: "Devin",
            planName: "Pro",
            windows: [
                QuotaWindow(
                    label: "Monthly Flow Actions",
                    windowKind: .monthly,
                    used: 780,
                    total: 1000,
                    resetDate: Calendar.current.date(from: DateComponents(
                        year: Calendar.current.component(.year, from: Date()),
                        month: Calendar.current.component(.month, from: Date()) + 1,
                        day: 1
                    )),
                    unit: "actions"
                )
            ],
            balances: [
                QuotaBalance(label: "Extra Balance", amount: 12.75, unit: "$")
            ],
            fetchState: .success
        )
    }
    public static var cursorSnapshot: QuotaSnapshot {
        QuotaSnapshot(
            providerID: .cursor,
            displayName: "Cursor",
            planName: "Pro",
            windows: [
                QuotaWindow(
                    label: "Fast Requests",
                    windowKind: .monthly,
                    used: 480,
                    total: 500,
                    resetDate: Calendar.current.date(from: DateComponents(
                        year: Calendar.current.component(.year, from: Date()),
                        month: Calendar.current.component(.month, from: Date()) + 1,
                        day: 1
                    )),
                    unit: "requests",
                    subtitle: "Premium model requests"
                ),
                QuotaWindow(
                    label: "Slow Requests",
                    windowKind: .monthly,
                    used: 1_200,
                    total: nil,
                    resetDate: nil,
                    unit: "requests",
                    subtitle: "Unlimited with Pro plan"
                )
            ],
            fetchState: .success
        )
    }
    public static var kimiSnapshot: QuotaSnapshot {
        QuotaSnapshot(
            providerID: .kimi,
            displayName: "Kimi Code",
            planName: "Pro",
            windows: [
                QuotaWindow(
                    label: "5H",
                    windowKind: .sliding,
                    used: 31,
                    total: 100,
                    resetDate: Date().addingTimeInterval(2 * 3600 + 30 * 60),
                    unit: "%",
                    subtitle: "Rolling 5h quota"
                ),
                QuotaWindow(
                    label: "Monthly",
                    windowKind: .monthly,
                    used: 21,
                    total: 100,
                    resetDate: Date().addingTimeInterval(18 * 24 * 3600),
                    unit: "%",
                    subtitle: "Kimi Code 17% · Kimi app 4%"
                )
            ],
            fetchState: .success
        )
    }
    public static var allSnapshots: [QuotaSnapshot] {
        [claudeSnapshot, codexSnapshot, openAIAPISnapshot, chatgptSnapshot, codexTelemetrySnapshot, devinSnapshot, cursorSnapshot, kimiSnapshot]
    }
    public static var staleSnapshot: QuotaSnapshot {
        QuotaSnapshot(
            providerID: .claude,
            displayName: "Claude",
            planName: "Pro",
            windows: [claudeSnapshot.windows[0]],
            fetchState: .success,
            fetchedAt: Date().addingTimeInterval(-7200)
        )
    }
    public static var errorSnapshot: QuotaSnapshot {
        QuotaSnapshot(
            providerID: .openai,
            displayName: "Codex",
            planName: nil,
            windows: [],
            fetchState: .error
        )
    }
    public static var notConfiguredSnapshot: QuotaSnapshot {
        QuotaSnapshot(
            providerID: .devin,
            displayName: "Devin",
            planName: nil,
            windows: [],
            fetchState: .notConfigured
        )
    }
}
