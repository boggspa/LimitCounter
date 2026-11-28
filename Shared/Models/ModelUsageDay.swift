import Foundation
















// MARK: - ModelUsageDay

nonisolated struct ModelUsageDay: Identifiable {
    var date: Date
    var tokens: Double = 0
    var requests: Int = 0
    var runs: Int = 0
    var id: Date { date }
}

