import CloudKit
import CryptoKit
import Foundation
#if os(iOS)
import UserNotifications
#endif


// MARK: - CloudKitSyncService (extension)

extension CloudKitSyncService {
    func loadDebugInfo() async -> CloudSyncDebugInfo {
        let accountStatus = await loadAccountStatus()
        let cachedSnapshotCount = QuotaSnapshotStore.shared.loadSnapshots().count

        #if os(iOS)
        let notificationSettings = await UNUserNotificationCenter.current().notificationSettings()
        let notificationsStatusTitle = notificationAuthorizationTitle(notificationSettings.authorizationStatus)
        #else
        let notificationsStatusTitle: String? = nil
        #endif

        return CloudSyncDebugInfo(
            roleTitle: {
                #if os(macOS)
                "Mac publisher"
                #else
                "iPhone viewer"
                #endif
            }(),
            accountStatusTitle: accountStatusTitle(accountStatus),
            accountHealthy: accountStatus == .available,
            cachedSnapshotCount: cachedSnapshotCount,
            subscriptionVersion: defaults.integer(forKey: subscriptionVersionKey),
            publishState: loadOperationState(.publish),
            fetchState: loadOperationState(.fetch),
            subscriptionState: loadOperationState(.subscriptions),
            lastRemoteNotificationAt: defaults.object(forKey: lastRemoteNotificationDateKey) as? Date,
            notificationsStatusTitle: notificationsStatusTitle
        )
    }
    func debugStateKey(for operation: CloudDebugOperation) -> String {
        switch operation {
        case .publish:
            return publishDebugStateKey
        case .fetch:
            return fetchDebugStateKey
        case .subscriptions:
            return subscriptionDebugStateKey
        }
    }
    func loadOperationState(_ operation: CloudDebugOperation) -> CloudSyncOperationDebugState {
        guard let data = defaults.data(forKey: debugStateKey(for: operation)),
              let state = try? decoder.decode(CloudSyncOperationDebugState.self, from: data) else {
            return .empty
        }

        return state
    }
    func saveOperationState(_ state: CloudSyncOperationDebugState, for operation: CloudDebugOperation) {
        guard let data = try? encoder.encode(state) else { return }
        defaults.set(data, forKey: debugStateKey(for: operation))
    }
    func cloudKitErrorDescription(_ error: Error, depth: Int = 0) -> String {
        guard let ckError = error as? CKError else {
            return error.localizedDescription
        }

        var parts = [
            "\(ckError.localizedDescription) [\(ckError.code)]"
        ]

        if depth < 2,
           let partialErrors = ckError.userInfo[CKPartialErrorsByItemIDKey] as? [CKRecord.ID: Error],
           !partialErrors.isEmpty {
            let partialSummary = partialErrors
                .sorted { $0.key.recordName < $1.key.recordName }
                .map { recordID, partialError in
                    "\(recordID.recordName)=\(cloudKitErrorDescription(partialError, depth: depth + 1))"
                }
                .joined(separator: ", ")
            parts.append("partialErrors{\(partialSummary)}")
        }

        return parts.joined(separator: " ")
    }
    func recordOperationAttempt(_ operation: CloudDebugOperation) {
        var state = loadOperationState(operation)
        state.lastAttemptAt = Date()
        saveOperationState(state, for: operation)
    }
    func recordOperationSuccess(_ operation: CloudDebugOperation) {
        var state = loadOperationState(operation)
        let now = Date()
        state.lastAttemptAt = state.lastAttemptAt ?? now
        state.lastSuccessAt = now
        state.lastErrorDescription = nil
        saveOperationState(state, for: operation)
    }
    func recordOperationFailure(_ operation: CloudDebugOperation, error: Error) {
        var state = loadOperationState(operation)
        state.lastAttemptAt = Date()
        state.lastErrorDescription = cloudKitErrorDescription(error)
        saveOperationState(state, for: operation)
    }
    func accountStatusTitle(_ status: CKAccountStatus) -> String {
        switch status {
        case .available:
            return "Connected"
        case .noAccount:
            return "No iCloud account"
        case .restricted:
            return "Restricted"
        case .couldNotDetermine:
            return "Could not determine"
        case .temporarilyUnavailable:
            return "Temporarily unavailable"
        @unknown default:
            return "Unknown"
        }
    }
    #if os(iOS)
    func notificationAuthorizationTitle(_ status: UNAuthorizationStatus) -> String {
        switch status {
        case .authorized, .provisional, .ephemeral:
            return "Allowed"
        case .denied:
            return "Denied"
        case .notDetermined:
            return "Not requested"
        @unknown default:
            return "Unknown"
        }
    }
    #endif
}
