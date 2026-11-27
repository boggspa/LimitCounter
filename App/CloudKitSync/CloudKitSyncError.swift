import CloudKit
import CryptoKit
import Foundation
#if os(iOS)
import UserNotifications
#endif

// MARK: - CloudKitSyncError
enum CloudKitSyncError: LocalizedError {
    case accountUnavailable
    case statusPublishFailed(String)
    case statusFetchFailed(String)

    var errorDescription: String? {
        switch self {
        case .accountUnavailable:
            return "iCloud is unavailable for CloudKit sync."
        case .statusPublishFailed(let message), .statusFetchFailed(let message):
            return message
        }
    }
}

struct CloudAlertDescriptor {
    let title: String
    let body: String
    let signature: String
    let windowLabel: String?
    let kind: CloudAlertKind
    var resetKind: QuotaResetKind? = nil
}

struct CloudSyncOperationDebugState: Codable, Equatable {
    var lastAttemptAt: Date?
    var lastSuccessAt: Date?
    var lastErrorDescription: String?

    static let empty = CloudSyncOperationDebugState()
}

struct CloudSyncDebugInfo: Equatable {
    let roleTitle: String
    let accountStatusTitle: String
    let accountHealthy: Bool
    let cachedSnapshotCount: Int
    let subscriptionVersion: Int
    let publishState: CloudSyncOperationDebugState
    let fetchState: CloudSyncOperationDebugState
    let subscriptionState: CloudSyncOperationDebugState
    let lastRemoteNotificationAt: Date?
    let notificationsStatusTitle: String?

    static let placeholder = CloudSyncDebugInfo(
        roleTitle: {
            #if os(macOS)
            "Mac publisher"
            #else
            "iPhone viewer"
            #endif
        }(),
        accountStatusTitle: "Checking…",
        accountHealthy: false,
        cachedSnapshotCount: 0,
        subscriptionVersion: 0,
        publishState: .empty,
        fetchState: .empty,
        subscriptionState: .empty,
        lastRemoteNotificationAt: nil,
        notificationsStatusTitle: nil
    )
}

enum CloudDebugOperation: String {
    case publish
    case fetch
    case subscriptions
}
