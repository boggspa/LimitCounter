import Combine
import Foundation


// MARK: - Detector (extension)

extension QuotaResetDetector {
    struct CreditOutcome {
        let signals: [QuotaSignal]
        let events: [QuotaResetEvent]
        let redeemedNow: Bool
    }
    struct WindowCandidate {
        let key: String
        let window: QuotaWindow
        let period: TimeInterval
        let pending: PendingReset
    }
    struct WindowConfirmation {
        let key: String
        let window: QuotaWindow
        let pending: PendingReset
        let period: TimeInterval
        let confirmedAt: Date
        let resetDateJumped: Bool
    }
    struct WindowKey {
        let string: String

        init(window: QuotaWindow) {
            string = [
                window.label.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
                window.windowKind.rawValue,
                window.unit.lowercased()
            ].joined(separator: "|")
        }
    }
}
