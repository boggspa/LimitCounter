import CloudKit
import CryptoKit
import Foundation
#if os(iOS)
import UserNotifications
#endif


// MARK: - CloudKitSyncService (extension)

extension CloudKitSyncService {
    /// Separate asset: never put a year's rollups into the quota/widget snapshot.
    /// The latest collecting Mac is the publisher, matching the existing status model.
    func publishModelUsage(_ archive: ModelUsageArchive) async throws {
        try await publishModelUsage(archive, recordID: modelUsageV2RecordID, hashKey: "cloudkit.modelUsage.publishedHash.v2")
        try await publishModelUsage(archive.legacySubset, recordID: modelUsageRecordID, hashKey: "cloudkit.modelUsage.publishedHash.v1")
    }
    func publishModelUsage(_ archive: ModelUsageArchive, recordID: CKRecord.ID, hashKey: String) async throws {
        let payload = try archive.cloudEncoded()
        let hash = SHA256.hash(data: payload).map { String(format: "%02x", $0) }.joined()
        guard defaults.string(forKey: hashKey) != hash else { return }
        guard try await container.accountStatus() == .available else { throw CloudKitSyncError.accountUnavailable }
        let record: CKRecord
        do {
            record = try await database.record(for: recordID)
            if let date = record["generatedAt"] as? Date, date > archive.generatedAt { return }
        } catch let error as CKError where error.code == .unknownItem {
            record = CKRecord(recordType: modelUsageRecordType, recordID: recordID)
        }
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("model-usage-\(UUID().uuidString).lzfse")
        try payload.write(to: url, options: .atomic)
        defer { try? FileManager.default.removeItem(at: url) }
        record["archive"] = CKAsset(fileURL: url)
        record["generatedAt"] = archive.generatedAt as NSDate
        record["schemaVersion"] = archive.version as NSNumber
        record["rateVersion"] = archive.rateVersion as NSString
        _ = try await database.save(record)
        // Only record success: a failed publication remains eligible for the next refresh.
        defaults.set(hash, forKey: hashKey)
    }
    @discardableResult
    func publishSnapshots(_ snapshots: [QuotaSnapshot]) async throws -> [CloudAlertPayload] {
        recordOperationAttempt(.publish)

        do {
            guard try await container.accountStatus() == .available else {
                throw CloudKitSyncError.accountUnavailable
            }

            let shouldForceStatusRepublish = loadOperationState(.publish).lastErrorDescription != nil
            var publishedHashes = defaults.dictionary(forKey: publishedHashKey) as? [String: String] ?? [:]
            if shouldForceStatusRepublish {
                publishedHashes = [:]
                print("[CloudKitSync] Previous publish failed — forcing full status republish")
            }
            var lastAlertSignatures = defaults.dictionary(forKey: lastAlertSignatureKey) as? [String: String] ?? [:]
            var publishedResetSignatures = defaults.stringArray(forKey: publishedResetSignaturesKey) ?? []
            for signature in lastAlertSignatures.values where signature.hasPrefix("reset|") {
                publishedResetSignatures = ResetAlertPublication.remember(signature, in: publishedResetSignatures)
            }
            var emittedAlerts: [CloudAlertPayload] = []
            var statusFailures: [String] = []
            var alertFailures: [String] = []

            let snapshotsByProvider = Dictionary(grouping: snapshots.filter { $0.providerID != .heatmap }, by: \.providerID)
            var failedProviders = Set<ProviderID>()
            for providerID in ProviderID.allCases {
                guard let accounts = snapshotsByProvider[providerID] else { continue }
                let providerKey = providerID.rawValue
                let statusSnapshots = accounts.map { cloudStatusSnapshot(for: $0) }
                // Version forces an upgrade publication even when readings have
                // not changed. Account order, labels and membership also matter.
                let currentHash = CloudSnapshotPayload.statusHash(for: statusSnapshots)
                let previousHash = publishedHashes[providerKey]

                if previousHash != currentHash {
                    do {
                        try await saveStatusRecord(CloudSnapshotPayload(snapshots: statusSnapshots), statusHash: currentHash)
                        publishedHashes[providerKey] = currentHash
                    } catch {
                        let detail = cloudKitErrorDescription(error)
                        statusFailures.append("\(providerKey): \(detail)")
                        failedProviders.insert(providerID)
                        print("[CloudKitSync] Status publish failed for \(providerKey): \(detail)")
                        continue
                    }
                }
            }

            for snapshot in snapshots where !failedProviders.contains(snapshot.providerID) {
                let providerKey = snapshot.accountKey.rawValue
                let alertDescriptor = alertDescriptor(for: snapshot)

                if let alertDescriptor {
                    let isReset = alertDescriptor.kind.isUsageReset || alertDescriptor.kind == .resetAvailable
                    if ResetAlertPublication.shouldPublish(
                        signature: alertDescriptor.signature, kind: alertDescriptor.kind,
                        lastSignature: lastAlertSignatures[providerKey], resetHistory: publishedResetSignatures
                    ) {
                        let createdAt = Date()
                        do {
                            let created = try await saveAlertRecord(snapshot, descriptor: alertDescriptor, createdAt: createdAt)
                            lastAlertSignatures[providerKey] = alertDescriptor.signature
                            if isReset {
                                publishedResetSignatures = ResetAlertPublication.remember(alertDescriptor.signature, in: publishedResetSignatures)
                                defaults.set(publishedResetSignatures, forKey: publishedResetSignaturesKey)
                            }
                            guard created else { continue }
                            emittedAlerts.append(
                                CloudAlertPayload(
                                    providerID: snapshot.providerID,
                                    title: alertDescriptor.title,
                                    body: alertDescriptor.body,
                                    signature: alertDescriptor.signature,
                                    createdAt: createdAt,
                                    windowLabel: alertDescriptor.windowLabel,
                                    kind: alertDescriptor.kind,
                                    resetKind: alertDescriptor.resetKind,
                                    accountSlot: snapshot.accountSlot,
                                    accountLabel: snapshot.accountLabel
                                )
                            )
                        } catch {
                            let detail = cloudKitErrorDescription(error)
                            alertFailures.append("\(providerKey): \(detail)")
                            print("[CloudKitSync] Alert publish failed for \(providerKey): \(detail)")
                        }
                    }
                } else {
                    lastAlertSignatures.removeValue(forKey: providerKey)
                }
            }

            defaults.set(publishedHashes, forKey: publishedHashKey)
            defaults.set(lastAlertSignatures, forKey: lastAlertSignatureKey)
            defaults.set(publishedResetSignatures, forKey: publishedResetSignaturesKey)

            if !statusFailures.isEmpty {
                let message = "Failed to publish CloudKit status records: \(statusFailures.joined(separator: "; "))"
                throw CloudKitSyncError.statusPublishFailed(message)
            }

            if !alertFailures.isEmpty {
                print("[CloudKitSync] Status records published; alert publish failures ignored: \(alertFailures.joined(separator: "; "))")
            }

            recordOperationSuccess(.publish)
            return emittedAlerts
        } catch {
            recordOperationFailure(.publish, error: error)
            throw error
        }
    }
    func saveStatusRecord(_ payload: CloudSnapshotPayload, statusHash: String) async throws {
        let snapshot = payload.primary
        let recordID = CKRecord.ID(recordName: statusRecordName(for: snapshot.providerID))
        let record = CKRecord(recordType: statusRecordType, recordID: recordID)

        record["providerID"] = snapshot.providerID.rawValue as NSString
        record["displayName"] = snapshot.displayName as NSString
        if let planName = snapshot.planName, !planName.isEmpty {
            record["planName"] = planName as NSString
        }
        record["fetchedAt"] = (payload.snapshots.map(\.fetchedAt).max() ?? snapshot.fetchedAt) as NSDate
        record["summary"] = snapshotSummary(for: snapshot) as NSString
        record["statusHash"] = statusHash as NSString
        let payloadData = try payload.encoded(maxBytes: maxCloudStatusPayloadBytes)
        record["payloadVersion"] = CloudSnapshotPayload.currentVersion as NSNumber
        record["payloadData"] = payloadData as NSData

        let operation = CKModifyRecordsOperation(recordsToSave: [record], recordIDsToDelete: [])
        operation.savePolicy = .changedKeys
        operation.qualityOfService = .userInitiated

        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            operation.modifyRecordsCompletionBlock = { _, _, error in
                if let error = error {
                    continuation.resume(throwing: error)
                } else {
                    continuation.resume()
                }
            }
            database.add(operation)
        }
    }
    func saveAlertRecord(_ snapshot: QuotaSnapshot, descriptor: CloudAlertDescriptor, createdAt: Date) async throws -> Bool {
        let isReset = descriptor.kind.isUsageReset || descriptor.kind == .resetAvailable
        let recordID = CKRecord.ID(recordName: isReset
            ? ResetAlertPublication.recordName(signature: descriptor.signature)
            : "alert.\(UUID().uuidString)")
        let record = CKRecord(recordType: alertRecordType, recordID: recordID)

        record["providerID"] = snapshot.providerID.rawValue as NSString
        record["title"] = descriptor.title as NSString
        record["body"] = descriptor.body as NSString
        record["signature"] = descriptor.signature as NSString
        record["kind"] = descriptor.kind.rawValue as NSString
        if let resetKind = descriptor.resetKind {
            record["resetKind"] = resetKind.rawValue as NSString
        }
        if let windowLabel = descriptor.windowLabel, !windowLabel.isEmpty {
            record["windowLabel"] = windowLabel as NSString
        }
        record["createdAt"] = createdAt as NSDate
        record["statusRecordName"] = statusRecordName(for: snapshot.providerID) as NSString

        do {
            _ = try await database.save(record)
            return true
        } catch let error as CKError where isReset && error.code == .serverRecordChanged {
            // Creation raced, or a prior successful response was lost. Never
            // rewrite its createdAt or emit another notification locally.
            guard let existing = error.userInfo[CKRecordChangedErrorServerRecordKey] as? CKRecord,
                  existing["signature"] as? String == descriptor.signature else { throw error }
            return false
        }
    }
    func statusRecordName(for providerID: ProviderID) -> String {
        "status.\(providerID.rawValue)"
    }
    func cloudStatusSnapshot(for snapshot: QuotaSnapshot) -> QuotaSnapshot {
        let now = Date()
        let eventCutoff = now.addingTimeInterval(-cloudStatusEventRetention)
        let analyticsCutoff = now.addingTimeInterval(-cloudStatusAnalyticsRetention)
        let compactEvents = compactCloudStatusEvents(
            snapshot.events,
            cutoff: eventCutoff,
            maxBuckets: maxCloudStatusEventBuckets
        )
        let compactAnalytics = snapshot.analyticsBuckets
            .filter { $0.endDate >= analyticsCutoff }
            .sorted { lhs, rhs in
                if lhs.endDate == rhs.endDate {
                    return lhs.id > rhs.id
                }
                return lhs.endDate > rhs.endDate
            }
            .prefix(maxCloudStatusAnalyticsBuckets)

        return copySnapshot(
            snapshot,
            events: Array(compactEvents),
            analyticsBuckets: Array(compactAnalytics)
        )
    }
    func copySnapshot(
        _ snapshot: QuotaSnapshot,
        events: [UsageEvent],
        analyticsBuckets: [UsageAnalyticsBucket]
    ) -> QuotaSnapshot {
        CloudSnapshotPayload.replacingActivity(in: snapshot, events: events, analyticsBuckets: analyticsBuckets)
    }
    func compactCloudStatusEvents(
        _ events: [UsageEvent],
        cutoff: Date,
        maxBuckets: Int
    ) -> [UsageEvent] {
        guard !events.isEmpty, maxBuckets > 0 else { return [] }

        let calendar = Calendar.current
        let recentEvents = events.filter { $0.timestamp >= cutoff }
        let grouped = Dictionary(grouping: recentEvents) { event in
            cloudStatusEventBucketStart(for: event.timestamp, calendar: calendar)
        }

        return grouped.map { bucketStart, bucketEvents in
            let tokenTotal = bucketEvents.compactMap(\.tokens).reduce(0, +)
            return UsageEvent(
                timestamp: bucketStart,
                tokens: tokenTotal > 0 ? tokenTotal : nil,
                model: dominantModel(in: bucketEvents),
                type: .bucket
            )
        }
        .sorted { $0.timestamp > $1.timestamp }
        .prefix(maxBuckets)
        .map { $0 }
    }
    func cloudStatusEventBucketStart(for date: Date, calendar: Calendar) -> Date {
        let dayStart = calendar.startOfDay(for: date)
        let hour = calendar.component(.hour, from: date)
        return calendar.date(byAdding: .hour, value: (hour / 2) * 2, to: dayStart) ?? date
    }
    func dominantModel(in events: [UsageEvent]) -> String? {
        var weights: [String: Double] = [:]
        for event in events {
            guard let model = event.model?.trimmingCharacters(in: .whitespacesAndNewlines),
                  !model.isEmpty else {
                continue
            }
            weights[model, default: 0] += event.tokens ?? 1
        }
        return weights.max { lhs, rhs in
            if lhs.value == rhs.value {
                return lhs.key > rhs.key
            }
            return lhs.value < rhs.value
        }?.key
    }
    func snapshotSummary(for snapshot: QuotaSnapshot) -> String {
        if let primaryWindow = snapshot.primaryWindow {
            return "\(snapshot.displayName): \(primaryWindow.measurementSummary)"
        }

        switch snapshot.fetchState {
        case .success:
            return "\(snapshot.displayName): available"
        case .error:
            return "\(snapshot.displayName): update failed"
        case .notConfigured:
            return "\(snapshot.displayName): not configured"
        }
    }
}
