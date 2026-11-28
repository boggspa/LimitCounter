import SwiftUI


// MARK: - HeatmapBucketKey

struct HeatmapBucketKey: Hashable {
    let dayStart: Date
    let row: Int
}


// MARK: - HeatmapTokenTotals

struct HeatmapTokenTotals {
    let today: Double
    let sevenDay: Double
    let thirtyDay: Double
}

