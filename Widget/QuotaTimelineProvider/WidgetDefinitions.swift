import WidgetKit
import SwiftUI
import AppIntents

// MARK: - Widget Definitions

public struct AIUsageWidget: Widget {
    public static let kind = "AIUsageWidget"

    public init() {}

    public var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: QuotaTimelineProvider()) { entry in
            QuotaWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("Limit Counter - All Sizes")
        .description("Small (1), Medium (2), Large (4), or Lock Screen.")
        .supportedFamilies({
            #if os(iOS)
            return [.systemSmall, .systemMedium, .systemLarge, .accessoryCircular, .accessoryRectangular, .accessoryInline]
            #else
            return [.systemSmall, .systemMedium, .systemLarge]
            #endif
        }())
        .contentMarginsDisabled()
    }
}

public struct AIUsageWidgetSingle: Widget {
    public static let kind = "AIUsageWidgetSingle"

    public init() {}

    public var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: QuotaTimelineProvider()) { entry in
            SingleProviderWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("Limit Counter - Single")
        .description("One provider in Medium or Large size.")
        .supportedFamilies([.systemMedium, .systemLarge])
        .contentMarginsDisabled()
    }
}

public struct AIUsageWidgetDouble: Widget {
    public static let kind = "AIUsageWidgetDouble"

    public init() {}

    public var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: QuotaTimelineProvider()) { entry in
            DoubleProviderWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("Limit Counter - Double")
        .description("Two providers side-by-side in Medium or Large.")
        .supportedFamilies([.systemMedium, .systemLarge])
        .contentMarginsDisabled()
    }
}

public struct AIUsageWidgetWide: Widget {
    public static let kind = "AIUsageWidgetWide"

    public init() {}

    public var body: some WidgetConfiguration {
        StaticConfiguration(kind: Self.kind, provider: QuotaTimelineProvider()) { entry in
            WideWidgetEntryView(entry: entry)
        }
        .configurationDisplayName("Limit Counter - Wide")
        .description("Large 2x4 grid showing up to 8 providers.")
        .supportedFamilies([.systemLarge])
        .contentMarginsDisabled()
    }
}

