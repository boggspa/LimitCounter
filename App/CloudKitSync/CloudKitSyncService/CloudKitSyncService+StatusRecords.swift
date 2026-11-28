import CloudKit
import CryptoKit
import Foundation
#if os(iOS)
import UserNotifications
#endif


// MARK: - CloudKitSyncService (extension)

extension CloudKitSyncService {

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
