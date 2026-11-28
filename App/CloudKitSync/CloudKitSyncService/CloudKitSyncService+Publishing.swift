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
}
