import Combine
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#endif



@MainActor
final class AppStateStore: ObservableObject {

    @Published var snapshots: [QuotaSnapshot]
    @Published var isSyncing = false
    @Published var lastSyncDate: Date?
    @Published var syncErrors: [ProviderID: String] = [:]
    @Published var usageAlerts: [CloudAlertPayload] = []
    @Published var modelUsage = ModelUsageArchiveStore.load()
    @Published var isIndexingModelUsage = false
    @Published var modelUsageStatus: String?
    @Published var modelUsageSyncError: String?
    @Published var pendingModelUsageNavigation = false
    @Published var usageResetHistory: [UsageResetHistoryEntry] = []
    @Published var pendingDeepLinkProviderID: ProviderID?
    @Published var pendingDeepLinkAccountKey: ProviderAccountKey?
    #if os(iOS)
    @Published var lastSeenAlertDate: Date?
    #endif
    @Published var isHeadlessMode: Bool {
        didSet {
            UserDefaults.standard.set(isHeadlessMode, forKey: "isHeadlessMode")
            #if os(macOS)
            updateActivationPolicy()
            #endif
        }
    }

    let syncCoordinator: SyncCoordinator
    let store: QuotaSnapshotStore
    let analyticsKeychain: KeychainService
    var modelUsageTask: Task<Void, Never>?
    var hasPublishedCurrentModelUsage = false
    let cloudSync = CloudKitSyncService.shared
    var hasBootstrapped = false
    var cloudPublishTask: Task<Void, Never>?
    var pendingCloudPublishSnapshots: [QuotaSnapshot]?
    let usageAlertsKey = "usageAlerts.activePayloads"
    let usageResetHistoryKey = "usageAlerts.resetHistory"
    let dismissedUsageAlertSignaturesKey = "usageAlerts.dismissedSignatures"
    let maxUsageAlerts = 8
    let maxDismissedUsageAlertSignatures = 300
    let usageAlertRetention: TimeInterval = 24 * 60 * 60
    let usageResetHistoryRetention: TimeInterval = 7 * 24 * 60 * 60
    let maxUsageResetHistoryEntries = 500
    let usageAlertEncoder: JSONEncoder = {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        return encoder
    }()
    let usageAlertDecoder: JSONDecoder = {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return decoder
    }()

    init(
        store: QuotaSnapshotStore? = nil,
        keychain: KeychainService? = nil
    ) {
        let resolvedStore = store ?? .shared
        let resolvedKeychain = keychain ?? .shared
        self.store = resolvedStore
        self.analyticsKeychain = resolvedKeychain
        let coordinator = SyncCoordinator(store: resolvedStore, keychain: resolvedKeychain)

        #if os(macOS)
        coordinator.register(CodexSessionProviderClient())
        coordinator.register(OpenAIUsageProviderClient())
        coordinator.register(ChatGPTLocalProviderClient())
        coordinator.register(CodexTelemetryProviderClient())
        coordinator.register(ClaudeProviderClient())
        coordinator.register(DevinProviderClient())
        coordinator.register(CursorProviderClient())
        coordinator.register(XSubscriptionProviderClient())
        coordinator.register(GeminiProviderClient())
        coordinator.register(KimiProviderClient())
        coordinator.register(GrokProviderClient())
        coordinator.register(AntigravityProviderClient())
        coordinator.register(MistralProviderClient())
        coordinator.register(DeepSeekProviderClient())
        coordinator.register(CerebrasProviderClient())
        coordinator.register(MetaProviderClient())
        coordinator.register(OllamaProviderClient())
        coordinator.register(OpenRouterProviderClient())
        coordinator.register(QwenProviderClient())
        coordinator.register(MimoProviderClient())
        coordinator.register(MiniMaxProviderClient())
        #endif

        self.syncCoordinator = coordinator

        let stored = resolvedStore.loadSnapshots()
        self.snapshots = stored.isEmpty ? Self.initialSnapshots : stored
        self.lastSyncDate = stored.map(\.fetchedAt).max()
        self.isHeadlessMode = UserDefaults.standard.bool(forKey: "isHeadlessMode")
        self.usageAlerts = loadStoredUsageAlerts()
        self.usageResetHistory = loadStoredUsageResetHistory()
        recordUsageResetHistory(usageAlerts)
    }

    static var initialSnapshots: [QuotaSnapshot] {
        #if os(iOS)
        []
        #else
        [
            QuotaSnapshot(
                providerID: .claude,
                displayName: ProviderID.claude.snapshotDisplayName,
                planName: nil,
                windows: [],
                fetchState: .notConfigured
            ),
            QuotaSnapshot(
                providerID: .openai,
                displayName: ProviderID.openai.snapshotDisplayName,
                planName: nil,
                windows: [],
                fetchState: .notConfigured
            ),
            QuotaSnapshot(
                providerID: .openaiAPI,
                displayName: ProviderID.openaiAPI.snapshotDisplayName,
                planName: nil,
                windows: [],
                fetchState: .notConfigured
            ),
            QuotaSnapshot(
                providerID: .chatgpt,
                displayName: ProviderID.chatgpt.snapshotDisplayName,
                planName: nil,
                windows: [],
                fetchState: .notConfigured
            ),
            QuotaSnapshot(
                providerID: .codexTelemetry,
                displayName: ProviderID.codexTelemetry.snapshotDisplayName,
                planName: nil,
                windows: [],
                fetchState: .notConfigured
            ),
            QuotaSnapshot(
                providerID: .devin,
                displayName: ProviderID.devin.snapshotDisplayName,
                planName: nil,
                windows: [],
                fetchState: .notConfigured
            ),
            QuotaSnapshot(
                providerID: .cursor,
                displayName: ProviderID.cursor.snapshotDisplayName,
                planName: nil,
                windows: [],
                fetchState: .notConfigured
            ),
            QuotaSnapshot(
                providerID: .gemini,
                displayName: ProviderID.gemini.snapshotDisplayName,
                planName: nil,
                windows: [],
                fetchState: .notConfigured
            ),
            QuotaSnapshot(
                providerID: .kimi,
                displayName: ProviderID.kimi.snapshotDisplayName,
                planName: nil,
                windows: [],
                fetchState: .notConfigured
            ),
            QuotaSnapshot(
                providerID: .openrouter,
                displayName: ProviderID.openrouter.snapshotDisplayName,
                planName: nil,
                windows: [],
                fetchState: .notConfigured
            )
        ]
        #endif
    }

    var visibleSnapshots: [QuotaSnapshot] {
        let visibility = ProviderVisibilityStore.shared
        return snapshots.filter { visibility.isVisible($0.providerID) }
    }

    var sevenDayResetCounts: [ProviderID: Int] {
        let cutoff = Date().addingTimeInterval(-usageResetHistoryRetention)
        return Dictionary(
            grouping: usageResetHistory.filter { $0.occurredAt >= cutoff },
            by: \.providerID
        )
        .mapValues { $0.count }
    }

    #if os(macOS)
    private func updateActivationPolicy() {
        if isHeadlessMode {
            NSApplication.shared.setActivationPolicy(.accessory)
        } else {
            NSApplication.shared.setActivationPolicy(.regular)
            NSApplication.shared.activate(ignoringOtherApps: true)
        }
    }

    #endif

}
