import Combine
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#endif



@MainActor

// MARK: - AppStateStore (extension)

extension AppStateStore {
    func openUsageAlert(_ alert: CloudAlertPayload) {
        pendingDeepLinkAccountKey = alert.accountKey
        dismissUsageAlert(alert)
    }
    func dismissUsageAlert(_ alert: CloudAlertPayload) {
        var dismissed = loadDismissedUsageAlertSignatures()
        dismissed.removeAll { $0 == alert.signature }
        dismissed.append(alert.signature)
        if dismissed.count > maxDismissedUsageAlertSignatures {
            dismissed.removeFirst(dismissed.count - maxDismissedUsageAlertSignatures)
        }
        UserDefaults.standard.set(dismissed, forKey: dismissedUsageAlertSignaturesKey)

        usageAlerts.removeAll { $0.signature == alert.signature }
        saveUsageAlerts()
    }
    func dismissAllUsageAlerts() {
        guard !usageAlerts.isEmpty else { return }

        var dismissed = loadDismissedUsageAlertSignatures()
        for signature in usageAlerts.map(\.signature) where !dismissed.contains(signature) {
            dismissed.append(signature)
        }
        if dismissed.count > maxDismissedUsageAlertSignatures {
            dismissed.removeFirst(dismissed.count - maxDismissedUsageAlertSignatures)
        }
        UserDefaults.standard.set(dismissed, forKey: dismissedUsageAlertSignaturesKey)

        usageAlerts = []
        saveUsageAlerts()
    }
    func ingestUsageAlerts(_ alerts: [CloudAlertPayload]) {
        recordUsageResetHistory(alerts)

        guard !alerts.isEmpty else {
            pruneStoredUsageAlerts()
            return
        }

        let dismissed = Set(loadDismissedUsageAlertSignatures())
        let now = Date()
        var merged = usageAlerts.filter {
            $0.isAnnounceable
                && $0.isRelevant(to: snapshots)
                && !dismissed.contains($0.signature)
                && now.timeIntervalSince($0.createdAt) <= usageAlertRetention
        }
        var seen = Set(merged.map(\.signature))

        let freshAlerts = alerts
            .filter {
                $0.isAnnounceable
                    && $0.isRelevant(to: snapshots)
                    && !dismissed.contains($0.signature)
                    && now.timeIntervalSince($0.createdAt) <= usageAlertRetention
            }
            .sorted { $0.createdAt < $1.createdAt }

        for alert in freshAlerts where seen.insert(alert.signature).inserted {
            merged.insert(alert, at: 0)
        }

        usageAlerts = Array(
            merged
                .sorted { $0.createdAt > $1.createdAt }
                .prefix(maxUsageAlerts)
        )
        saveUsageAlerts()
    }
    func pruneStoredUsageAlerts() {
        recordUsageResetHistory([])

        let dismissed = Set(loadDismissedUsageAlertSignatures())
        let now = Date()
        let pruned = usageAlerts.filter {
            $0.isAnnounceable && $0.isRelevant(to: snapshots)
                && !dismissed.contains($0.signature)
                && now.timeIntervalSince($0.createdAt) <= usageAlertRetention
        }
        guard pruned != usageAlerts else { return }
        usageAlerts = pruned
        saveUsageAlerts()
    }
    func loadStoredUsageAlerts() -> [CloudAlertPayload] {
        guard let data = UserDefaults.standard.data(forKey: usageAlertsKey),
              let decoded = try? usageAlertDecoder.decode([CloudAlertPayload].self, from: data) else {
            return []
        }

        let dismissed = Set(loadDismissedUsageAlertSignatures())
        let now = Date()
        return decoded
            .filter {
                $0.isAnnounceable
                    && $0.isRelevant(to: snapshots)
                    && !dismissed.contains($0.signature)
                    && now.timeIntervalSince($0.createdAt) <= usageAlertRetention
            }
            .sorted { $0.createdAt > $1.createdAt }
    }
    func saveUsageAlerts() {
        guard let data = try? usageAlertEncoder.encode(usageAlerts) else { return }
        UserDefaults.standard.set(data, forKey: usageAlertsKey)
    }
    func loadStoredUsageResetHistory() -> [UsageResetHistoryEntry] {
        guard let data = UserDefaults.standard.data(forKey: usageResetHistoryKey),
              let decoded = try? usageAlertDecoder.decode([UsageResetHistoryEntry].self, from: data) else {
            return []
        }

        let cutoff = Date().addingTimeInterval(-usageResetHistoryRetention)
        return decoded
            .filter { $0.occurredAt >= cutoff }
            .sorted { $0.occurredAt > $1.occurredAt }
    }
    func recordUsageResetHistory(_ alerts: [CloudAlertPayload]) {
        let now = Date()
        let cutoff = now.addingTimeInterval(-usageResetHistoryRetention)
        var history = usageResetHistory.filter { $0.occurredAt >= cutoff && $0.occurredAt <= now }
        var signatures = Set(history.map(\.signature))

        for alert in alerts where alert.kind.isUsageReset && alert.createdAt >= cutoff && alert.createdAt <= now {
            guard signatures.insert(alert.signature).inserted else { continue }
            history.append(UsageResetHistoryEntry(alert: alert))
        }

        history = Array(
            history
                .sorted { $0.occurredAt > $1.occurredAt }
                .prefix(maxUsageResetHistoryEntries)
        )

        guard history != usageResetHistory else { return }
        usageResetHistory = history

        if let data = try? usageAlertEncoder.encode(history) {
            UserDefaults.standard.set(data, forKey: usageResetHistoryKey)
        }
    }
    func loadDismissedUsageAlertSignatures() -> [String] {
        UserDefaults.standard.array(forKey: dismissedUsageAlertSignaturesKey) as? [String] ?? []
    }
}
