import CloudKit
import CryptoKit
import Foundation
#if os(iOS)
import UserNotifications
#endif


// MARK: - CloudKitSyncService (extension)

extension CloudKitSyncService {
    func isCloudKitNotification(_ userInfo: [AnyHashable: Any]) -> Bool {
        CKNotification(fromRemoteNotificationDictionary: userInfo) != nil
    }
    func markRemoteNotificationReceived() {
        defaults.set(Date(), forKey: lastRemoteNotificationDateKey)
    }
    func hasVisibleAlertPayload(_ userInfo: [AnyHashable: Any]) -> Bool {
        guard let aps = userInfo["aps"] as? [AnyHashable: Any],
              let alert = aps["alert"] else {
            return false
        }

        if let text = alert as? String {
            return !text.isEmpty
        }

        if let fields = alert as? [AnyHashable: Any] {
            return !fields.isEmpty
        }

        return false
    }
    func providerID(fromNotificationUserInfo userInfo: [AnyHashable: Any]) -> ProviderID? {
        if let raw = userInfo["providerID"] as? String,
           let providerID = ProviderID(rawValue: raw) {
            return providerID
        }

        return extractAlertPayloads(from: userInfo).first?.providerID
    }
    func accountKey(fromNotificationUserInfo userInfo: [AnyHashable: Any]) -> ProviderAccountKey? {
        if let payload = extractAlertPayloads(from: userInfo).first { return payload.accountKey }
        guard let raw = userInfo["providerID"] as? String, let providerID = ProviderID(rawValue: raw) else { return nil }
        let metadata = CloudAlertPayload.cloudAccount(from: userInfo["signature"] as? String ?? "", providerID: providerID)
        return ProviderAccountKey(providerID: providerID, slot: userInfo["accountSlot"] as? String ?? metadata.slot)
    }
    func extractAlertPayloads(from userInfo: [AnyHashable: Any]) -> [CloudAlertPayload] {
        guard let notification = CKNotification(fromRemoteNotificationDictionary: userInfo) as? CKQueryNotification,
              notification.subscriptionID == alertSubscriptionID,
              let fields = notification.recordFields else {
            return []
        }
        guard let payload = decodeAlertFields(fields) else { return [] }
        return [payload]
    }
    func alertDescriptor(for snapshot: QuotaSnapshot) -> CloudAlertDescriptor? {
        guard let descriptor = baseAlertDescriptor(for: snapshot) else { return nil }
        return CloudAlertDescriptor(
            title: descriptor.title, body: descriptor.body,
            signature: CloudAlertPayload.cloudSignature(descriptor.signature, account: snapshot.accountKey, label: snapshot.accountLabel),
            windowLabel: descriptor.windowLabel, kind: descriptor.kind, resetKind: descriptor.resetKind
        )
    }
    func baseAlertDescriptor(for snapshot: QuotaSnapshot) -> CloudAlertDescriptor? {
        guard snapshot.providerID != .heatmap,
              snapshot.providerID != .codexTelemetry else {
            return nil
        }

        if let resetAlert = UsageResetAlertBuilder.resetAlert(
            for: snapshot,
            noticedAt: Date(),
            freshnessWindow: 30 * 60
        ) {
            guard resetAlert.isAnnounceable else { return nil }
            return CloudAlertDescriptor(
                title: resetAlert.title,
                body: resetAlert.body,
                signature: resetAlert.signature,
                windowLabel: resetAlert.windowLabel,
                kind: resetAlert.kind,
                resetKind: resetAlert.resetKind
            )
        }

        switch snapshot.fetchState {
        case .error:
            return CloudAlertDescriptor(
                title: "\(snapshot.accountDisplayName) sync issue",
                body: "Check your local credentials and logs.",
                signature: "error",
                windowLabel: nil,
                kind: .error
            )
        case .success, .notConfigured:
            break
        }

        if let exhausted = snapshot.windows.first(where: { $0.hasExplicitLimit && $0.fractionUsed >= 1.0 }) {
            return CloudAlertDescriptor(
                title: "\(snapshot.accountDisplayName) — 100% used",
                body: "\(exhausted.label): \(exhausted.measurementSummary). Resets in \(resetCountdown(for: exhausted.resetDate)).",
                signature: "exhausted|\(exhausted.label)",
                windowLabel: exhausted.label,
                kind: .threshold
            )
        }

        if let critical = snapshot.windows.first(where: { $0.hasExplicitLimit && $0.fractionUsed >= 0.95 }) {
            return CloudAlertDescriptor(
                title: "\(snapshot.accountDisplayName) — 95% used",
                body: "\(critical.label): \(critical.measurementSummary). Resets in \(resetCountdown(for: critical.resetDate)).",
                signature: "critical|\(critical.label)",
                windowLabel: critical.label,
                kind: .threshold
            )
        }

        if let warning = snapshot.windows.first(where: { $0.hasExplicitLimit && $0.fractionUsed >= 0.90 }) {
            return CloudAlertDescriptor(
                title: "\(snapshot.accountDisplayName) — 90% used",
                body: "\(warning.label): \(warning.measurementSummary). Resets in \(resetCountdown(for: warning.resetDate)).",
                signature: "warning|\(warning.label)",
                windowLabel: warning.label,
                kind: .threshold
            )
        }

        return nil
    }
    func resetCountdown(for date: Date?) -> String {
        guard let date else { return "soon" }
        let seconds = date.timeIntervalSinceNow
        guard seconds > 0 else { return "now" }
        let totalMinutes = max(Int(seconds / 60), 1)
        let h = totalMinutes / 60
        let m = totalMinutes % 60
        if h > 0 && m > 0 { return "\(h)h \(m)m" }
        if h > 0 { return "\(h)h" }
        return "\(m)m"
    }
}
