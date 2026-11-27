import WidgetKit
import SwiftUI
import AppIntents

// MARK: - Preview

struct AIUsageWidget_Previews: PreviewProvider {
    static var previews: some View {
        Group {
            QuotaWidgetEntryView(
                entry: QuotaWidgetEntry(date: .now, snapshots: [MockData.claudeSnapshot], allSnapshots: MockData.allSnapshots)
            )
            .previewContext(WidgetPreviewContext(family: .systemSmall))

            QuotaWidgetEntryView(
                entry: QuotaWidgetEntry(date: .now, snapshots: MockData.allSnapshots, allSnapshots: MockData.allSnapshots)
            )
            .previewContext(WidgetPreviewContext(family: .systemMedium))

            QuotaWidgetEntryView(
                entry: QuotaWidgetEntry(date: .now, snapshots: MockData.allSnapshots, allSnapshots: MockData.allSnapshots)
            )
            .previewContext(WidgetPreviewContext(family: .systemLarge))

            SingleProviderWidgetEntryView(
                entry: QuotaWidgetEntry(date: .now, snapshots: [MockData.codexSnapshot], allSnapshots: MockData.allSnapshots)
            )
            .previewContext(WidgetPreviewContext(family: .systemMedium))

            SingleProviderWidgetEntryView(
                entry: QuotaWidgetEntry(date: .now, snapshots: [MockData.codexSnapshot], allSnapshots: MockData.allSnapshots)
            )
            .previewContext(WidgetPreviewContext(family: .systemLarge))

            DoubleProviderWidgetEntryView(
                entry: QuotaWidgetEntry(date: .now, snapshots: Array(MockData.allSnapshots.prefix(2)), allSnapshots: MockData.allSnapshots)
            )
            .previewContext(WidgetPreviewContext(family: .systemMedium))

            DoubleProviderWidgetEntryView(
                entry: QuotaWidgetEntry(date: .now, snapshots: Array(MockData.allSnapshots.prefix(2)), allSnapshots: MockData.allSnapshots)
            )
            .previewContext(WidgetPreviewContext(family: .systemLarge))

            WideWidgetEntryView(
                entry: QuotaWidgetEntry(date: .now, snapshots: MockData.allSnapshots + MockData.allSnapshots, allSnapshots: MockData.allSnapshots + MockData.allSnapshots)
            )
            .previewContext(WidgetPreviewContext(family: .systemLarge))
        }
    }
}
