import Foundation












// MARK: - ModelUsageCoverage

nonisolated struct ModelUsageCoverage: Codable, Equatable, Sendable {
    var source: String
    var scannedAt: Date
    var firstEvent: Date?
    var lastEvent: Date?
    var files: Int
    var unreadableFiles: Int
    var malformedLines: Int
    var status: String
}

