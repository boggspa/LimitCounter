import WidgetKit
import SwiftUI
import AppIntents

// MARK: - Selective Widget Definition

public struct SelectQuotaWidget: Widget {
    public static let kind = "SelectQuotaWidget"

    public init() {}

    public var body: some WidgetConfiguration {
        AppIntentConfiguration(kind: Self.kind, intent: SelectQuotaIntent.self, provider: SelectQuotaTimelineProvider()) { entry in
            QuotaWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("Custom Dashboard")
        .description("Choose exactly which models and metrics to show (e.g., Gemini Pro, Codex Weekly).")
        .supportedFamilies({
            #if os(iOS)
            return [.accessoryCircular, .accessoryRectangular, .accessoryInline, .systemSmall, .systemMedium, .systemLarge]
            #else
            return [.systemSmall, .systemMedium, .systemLarge]
            #endif
        }())
    }
}

