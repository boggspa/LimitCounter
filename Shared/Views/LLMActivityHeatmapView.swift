import SwiftUI

public struct LLMActivityHeatmapView: View {
    let columns = 30 // Days
    let rows = 12    // 2-hour blocks

    // Processed data to avoid O(N^2) lookups in render loop
    let allEvents: [UsageEvent]
    let eventToProvider: [UUID: ProviderID]
    let bucketMap: [HeatmapBucketKey: [UsageEvent]]

    public init(snapshots: [QuotaSnapshot]) {
        self.init(snapshots: snapshots, modelUsage: nil)
    }

    init(snapshots: [QuotaSnapshot], modelUsage: ModelUsageArchive?) {
        let now = Date()
        let history = modelUsage?.heatmapHistory(now: now) ?? ActivityHeatmapHistory()
        let (events, hosts) = history.activity(snapshots: snapshots, now: now)
        self.allEvents = events
        self.eventToProvider = hosts

        // Pre-bucket the events by local day + 2-hour row, resolving each 15-minute
        // slot's calendar position once.
        let calendar = Calendar.current
        var keys: [Int: HeatmapBucketKey] = [:]
        self.bucketMap = Dictionary(grouping: events) { event in
            let slot = Int(floor(event.timestamp.timeIntervalSince1970 / 900))
            if let key = keys[slot] { return key }
            let key = Self.bucketKey(for: event.timestamp, calendar: calendar)
            keys[slot] = key
            return key
        }
    }



    public var body: some View {
        GlassCardContainer(style: .panel, accent: ProGlassTheme.accent, cornerRadius: 16) {
            VStack(alignment: .leading, spacing: 8) {
                summaryHeader

                HStack(alignment: .top, spacing: 6) {
                    timeLabels

                    ScrollViewReader { proxy in
                        ScrollView(.horizontal, showsIndicators: false) {
                            gridContent
                                .id("grid")
                                .onAppear {
                                    proxy.scrollTo("grid", anchor: .trailing)
                                }
                        }
                    }
                }
            }
            .padding(4)
        }
    }










}



// MARK: - Color Interpolation Helper

