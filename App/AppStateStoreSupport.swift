import Combine
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#endif



@MainActor

// MARK: - UsageResetHistoryEntry

struct UsageResetHistoryEntry: Codable, Hashable {
    let providerID: ProviderID
    let signature: String
    let occurredAt: Date

    init(alert: CloudAlertPayload) {
        providerID = alert.providerID
        signature = alert.signature
        occurredAt = alert.createdAt
    }
}

