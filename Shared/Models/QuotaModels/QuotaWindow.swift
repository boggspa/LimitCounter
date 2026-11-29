import CryptoKit
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Quota Window

public struct QuotaWindow: Codable, Identifiable, Equatable, Hashable {
    public let id: UUID
    public let label: String
    public let windowKind: QuotaWindowKind
    public let used: Double
    public let total: Double?
    public let resetDate: Date?        // nil = rolling or unavailable
    public let unit: String            // "tokens", "requests", "USD"
    public let subtitle: String?       // optional extra context line












    public nonisolated init(
        id: UUID = UUID(),
        label: String,
        windowKind: QuotaWindowKind,
        used: Double,
        total: Double? = nil,
        resetDate: Date? = nil,
        unit: String,
        subtitle: String? = nil
    ) {
        self.id = id
        self.label = label
        self.windowKind = windowKind
        self.used = used
        self.total = total
        self.resetDate = resetDate
        self.unit = unit
        self.subtitle = subtitle
    }
}

