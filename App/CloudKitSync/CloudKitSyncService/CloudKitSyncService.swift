import CloudKit
import CryptoKit
import Foundation
#if os(iOS)
import UserNotifications
#endif

// MARK: - CloudKitSyncService

// MARK: - CloudKitSyncService
@MainActor
final class CloudKitSyncService {
    static let shared = CloudKitSyncService()

    let container = CKContainer.default()
    let database: CKDatabase

    let statusRecordType = "UsageStatus"
    let alertRecordType = "UsageAlertEvent"
    let statusSubscriptionID = "usage-status-silent-v1"
    let alertSubscriptionID = "usage-alert-visible-v1"
    let viewerSubscriptionVersion = 5
    let alertPayloadKeys = ["providerID", "title", "body", "signature", "createdAt", "windowLabel", "kind"]
    let alertTitleLocalizationKey = "CLOUD_USAGE_ALERT_TITLE"
    let alertBodyLocalizationKey = "CLOUD_USAGE_ALERT_BODY"

    let subscriptionVersionKey = "cloudkit.viewerSubscriptionVersion"
    let publishedHashKey = "cloudkit.publishedStatusHashes"
    let lastAlertSignatureKey = "cloudkit.lastAlertSignatures"
    let publishedResetSignaturesKey = "cloudkit.publishedResetSignatures.v1"
    let publishDebugStateKey = "cloudkit.debug.publish"
    let fetchDebugStateKey = "cloudkit.debug.fetch"
    let subscriptionDebugStateKey = "cloudkit.debug.subscriptions"
    let lastRemoteNotificationDateKey = "cloudkit.debug.lastRemoteNotification"

    let defaults = UserDefaults.standard
    let encoder = JSONEncoder()
    let decoder = JSONDecoder()
    let cloudStatusEventRetention: TimeInterval = 31 * 24 * 60 * 60
    let maxCloudStatusEventBuckets = 30 * 12
    let cloudStatusAnalyticsRetention: TimeInterval = 60 * 24 * 60 * 60
    let maxCloudStatusAnalyticsBuckets = 120
    let maxCloudStatusPayloadBytes = 750_000
    let modelUsageRecordType = "ModelUsageArchive"
    /// Schema 1 subset (Codex and Claude only) for builds that attribute every other
    /// source to Claude; current builds read the schema 2 record first.
    let modelUsageRecordID = CKRecord.ID(recordName: "model-usage-rollups-v1")
    let modelUsageV2RecordID = CKRecord.ID(recordName: "model-usage-rollups-v2")

    init() {
        database = container.privateCloudDatabase
        encoder.dateEncodingStrategy = .iso8601
        decoder.dateDecodingStrategy = .iso8601
    }

}
