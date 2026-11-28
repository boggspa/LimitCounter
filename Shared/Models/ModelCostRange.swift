import Foundation





// MARK: - ModelCostRange

/// An exact API-equivalent has equal bounds; a range is never presented as one figure.
nonisolated struct ModelCostRange: Equatable, Sendable {
    var low: Double
    var high: Double
    var exact: Bool
}

