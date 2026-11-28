import CryptoKit
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif


// MARK: - UsageAnalyticsInsightKind

public enum UsageAnalyticsInsightKind: String, Codable, Hashable {
    case budgetStatus
    case projectedMonth
    case usageSpike
    case topModel
}


// MARK: - UsageAnalyticsInsight

public struct UsageAnalyticsInsight: Identifiable, Equatable, Hashable {
    public let id: String
    public let kind: UsageAnalyticsInsightKind
    public let title: String
    public let message: String
    public let severity: QuotaSignalSeverity

    public init(
        id: String? = nil,
        kind: UsageAnalyticsInsightKind,
        title: String,
        message: String,
        severity: QuotaSignalSeverity
    ) {
        self.kind = kind
        self.title = title
        self.message = message
        self.severity = severity
        self.id = id ?? [kind.rawValue, title, message].joined(separator: "|")
    }
}

