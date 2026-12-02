import WidgetKit
import SwiftUI
import AppIntents

// MARK: - Timeline Entry

public struct QuotaWidgetEntry: TimelineEntry {
    public let date: Date
    public let snapshots: [QuotaSnapshot]
    public let allSnapshots: [QuotaSnapshot]

    var heatmapHistory: ActivityHeatmapHistory? = nil

    public static var placeholder: QuotaWidgetEntry {
        QuotaWidgetEntry(date: .now, snapshots: [MockData.claudeSnapshot], allSnapshots: MockData.allSnapshots)
    }
}

