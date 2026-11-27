import WidgetKit
import SwiftUI
import AppIntents

// MARK: - Widget Bundle

#if !WIDGET_ACCOUNT_PARITY_TESTS
@main
#endif
public struct AIUsageTrackerWidgetBundle: WidgetBundle {
    public init() {}

    public var body: some Widget {
        AIUsageWidget()
        SelectQuotaWidget()
        AIUsageWidgetSingle()
        AIUsageWidgetDouble()
        AIUsageWidgetWide()
        AIUsageHeatmapWidget()
        #if os(iOS)
        AIUsageLockScreenMetersWidget()
        AIUsageLockScreenTrioWidget()
        #endif
        if #available(iOS 18.0, macOS 26.0, *) {
            AIUsageControl()
            AIUsageRefreshControl()
        }
    }
}

