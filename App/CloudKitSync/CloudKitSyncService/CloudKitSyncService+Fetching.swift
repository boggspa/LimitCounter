import CloudKit
import CryptoKit
import Foundation
#if os(iOS)
import UserNotifications
#endif


// MARK: - CloudKitSyncService (extension)

extension CloudKitSyncService {
    /// Prefers the schema 2 record; falls back to schema 1 until a current Mac publishes.
    func fetchModelUsage() async throws -> ModelUsageArchive? {
        guard try await container.accountStatus() == .available else { throw CloudKitSyncError.accountUnavailable }
        for recordID in [modelUsageV2RecordID, modelUsageRecordID] {
            do {
                let record = try await database.record(for: recordID)
                guard let asset = record["archive"] as? CKAsset, let url = asset.fileURL else { continue }
                let data = try Data(contentsOf: url)
                return try ModelUsageArchive.decodeCloud(data)
            } catch let error as CKError where error.code == .unknownItem { continue }
        }
        return nil
    }
    func ensureModelUsageSubscription() async throws {
        let id = "model-usage-rollups-silent-v1"
        guard !defaults.bool(forKey: "cloudkit.\(id)") else { return }
        let subscription = CKQuerySubscription(recordType: modelUsageRecordType, predicate: NSPredicate(value: true),
            subscriptionID: id, options: [.firesOnRecordCreation, .firesOnRecordUpdate])
        let info = CKSubscription.NotificationInfo(); info.shouldSendContentAvailable = true
        subscription.notificationInfo = info
        _ = try await database.modifySubscriptions(saving: [subscription], deleting: [])
        defaults.set(true, forKey: "cloudkit.\(id)")
    }
    func ensureViewerSubscriptions() async throws {
        recordOperationAttempt(.subscriptions)

        do {
            guard try await container.accountStatus() == .available else {
                throw CloudKitSyncError.accountUnavailable
            }

            let installedVersion = defaults.integer(forKey: subscriptionVersionKey)
            if installedVersion < viewerSubscriptionVersion {
                let statusSubscription = CKQuerySubscription(
                    recordType: statusRecordType,
                    predicate: NSPredicate(value: true),
                    subscriptionID: statusSubscriptionID,
                    options: [.firesOnRecordCreation, .firesOnRecordUpdate, .firesOnRecordDeletion]
                )
                let statusInfo = CKSubscription.NotificationInfo()
                statusInfo.shouldSendContentAvailable = true
                statusSubscription.notificationInfo = statusInfo

                let alertSubscription = CKQuerySubscription(
                    recordType: alertRecordType,
                    predicate: NSPredicate(value: true),
                    subscriptionID: alertSubscriptionID,
                    options: [.firesOnRecordCreation]
                )
                let alertInfo = CKSubscription.NotificationInfo()
                alertInfo.shouldSendContentAvailable = true
                alertInfo.titleLocalizationKey = alertTitleLocalizationKey
                alertInfo.titleLocalizationArgs = ["title"]
                alertInfo.alertLocalizationKey = alertBodyLocalizationKey
                alertInfo.alertLocalizationArgs = ["body"]
                alertInfo.subtitle = "Usage update"
                alertInfo.soundName = "default"
                alertInfo.category = AlertNotificationContent.categoryIdentifier
                alertInfo.desiredKeys = alertPayloadKeys
                alertSubscription.notificationInfo = alertInfo

                _ = try await database.modifySubscriptions(
                    saving: [statusSubscription, alertSubscription],
                    deleting: []
                )

                defaults.set(viewerSubscriptionVersion, forKey: subscriptionVersionKey)
            }

            recordOperationSuccess(.subscriptions)
        } catch {
            recordOperationFailure(.subscriptions, error: error)
            throw error
        }
    }
    func fetchRemoteSnapshots(retaining cachedSnapshots: [QuotaSnapshot] = []) async throws -> [QuotaSnapshot] {
        recordOperationAttempt(.fetch)

        do {
            guard try await container.accountStatus() == .available else {
                throw CloudKitSyncError.accountUnavailable
            }

            var payloads: [CloudSnapshotPayload] = []
            var failures: [String] = []

            for providerID in ProviderID.allCases {
                // Skip the heatmap virtual provider
                guard providerID != .heatmap else { continue }

                let recordID = CKRecord.ID(recordName: statusRecordName(for: providerID))

                do {
                    let record = try await database.record(for: recordID)
                    guard let payloadData = record["payloadData"] as? Data else {
                        throw CloudSnapshotPayload.PayloadError.invalidRoster
                    }
                    let payload = try decoder.decode(CloudSnapshotPayload.self, from: payloadData)
                    try payload.validate(providerID: providerID)
                    payloads.append(payload)
                } catch let error as CKError where error.code == .unknownItem {
                    continue
                } catch {
                    failures.append(providerID.displayName)
                    print("[CloudKitSync] Failed to decode record for \(providerID.rawValue): \(error.localizedDescription)")
                    continue
                }
            }

            if failures.isEmpty {
                recordOperationSuccess(.fetch)
            } else {
                recordOperationFailure(.fetch, error: CloudKitSyncError.statusFetchFailed(
                    "Kept cached accounts for providers that could not be refreshed: \(failures.joined(separator: ", "))."
                ))
            }
            return CloudSnapshotPayload.merging(payloads, into: cachedSnapshots)
        } catch {
            recordOperationFailure(.fetch, error: error)
            throw error
        }
    }
    func fetchRecentAlerts(since: Date?, limit: Int = 20) async throws -> [CloudAlertPayload] {
        guard try await container.accountStatus() == .available else {
            throw CloudKitSyncError.accountUnavailable
        }

        let predicate: NSPredicate
        if let since {
            predicate = NSPredicate(format: "createdAt > %@", since as NSDate)
        } else {
            predicate = NSPredicate(value: true)
        }

        let query = CKQuery(recordType: alertRecordType, predicate: predicate)
        query.sortDescriptors = [NSSortDescriptor(key: "createdAt", ascending: false)]

        let operation = CKQueryOperation(query: query)
        operation.resultsLimit = limit
        operation.qualityOfService = .userInitiated
        operation.desiredKeys = alertPayloadKeys

        var collected: [CloudAlertPayload] = []
        operation.recordMatchedBlock = { _, result in
            if case .success(let record) = result {
                var fields: [String: Any] = [:]
                for key in record.allKeys() {
                    if let value = record[key] {
                        fields[key] = value
                    }
                }
                if let payload = self.decodeAlertFields(fields) {
                    collected.append(payload)
                }
            }
        }

        return try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<[CloudAlertPayload], Error>) in
            operation.queryResultBlock = { result in
                switch result {
                case .success:
                    continuation.resume(returning: collected)
                case .failure(let error):
                    continuation.resume(throwing: error)
                }
            }
            self.database.add(operation)
        }
    }
    func decodeAlertFields(_ fields: [String: Any]) -> CloudAlertPayload? {
        guard let providerRaw = fields["providerID"] as? String,
              let providerID = ProviderID(rawValue: providerRaw),
              let title = fields["title"] as? String,
              let body = fields["body"] as? String,
              let signature = fields["signature"] as? String else {
            return nil
        }
        let parsed = CloudAlertPayload.parse(signature: signature)
        let account = CloudAlertPayload.cloudAccount(from: signature, providerID: providerID)
        let createdAt = (fields["createdAt"] as? Date) ?? Date()
        let fieldLabel = (fields["windowLabel"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines)
        let fieldKind = (fields["kind"] as? String).flatMap(CloudAlertKind.init(rawValue:))
        let fieldResetKind = (fields["resetKind"] as? String).flatMap(QuotaResetKind.init(rawValue:))
        return CloudAlertPayload(
            providerID: providerID,
            title: title,
            body: body,
            signature: signature,
            createdAt: createdAt,
            windowLabel: fieldLabel?.isEmpty == false ? fieldLabel : parsed.windowLabel,
            kind: fieldKind ?? parsed.kind,
            resetKind: fieldResetKind ?? parsed.resetKind,
            accountSlot: account.slot,
            accountLabel: account.label ?? QuotaSnapshotStore.shared.snapshot(
                for: ProviderAccountKey(providerID: providerID, slot: account.slot)
            )?.accountLabel
        )
    }
    func reinstallViewerSubscriptions() async throws {
        defaults.removeObject(forKey: subscriptionVersionKey)
        try await ensureViewerSubscriptions()
    }
    func loadAccountStatus() async -> CKAccountStatus {
        do {
            return try await container.accountStatus()
        } catch {
            return .couldNotDetermine
        }
    }
}
