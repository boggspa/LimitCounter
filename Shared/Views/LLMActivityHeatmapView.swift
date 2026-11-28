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
        // 1. Extract all events once, dropping duplicates. See
        // `UsageEventDeduplicator` for the two duplication modes this covers.
        var events = UsageEventDeduplicator.flatten(snapshots)

        // 2. Create a fast lookup for event -> provider
        var providerMap: [UUID: ProviderID] = [:]
        for snapshot in snapshots {
            for event in snapshot.events {
                // Coalesce telemetry
                providerMap[event.id] = (snapshot.providerID == .codexTelemetry ? .openai : snapshot.providerID)
            }
        }
        // Prefer model-aware ledger rows once available. This replaces the host's
        // total-only event copy instead of adding a second view of the same calls.
        // Other ledger sources (TaskWraith runs, provider CLIs) already reach this map
        // through their cards' events, so they are never added a second time.
        let cutoff = Date().addingTimeInterval(-31 * 86400)
        let rollups = modelUsage?.buckets.filter { row in
            row.start >= cutoff && row.start <= Date()
                && (ModelUsageSourceIdentity.replacedSnapshotHost(row.source) != nil || ModelUsageSourceIdentity.isHub(row.source))
        } ?? []
        // Only the ledger sources that stand in for a card's own events replace them.
        // Provider Hub's rows add to the grid instead: they record requests no card knows.
        let hosts = Set(rollups.compactMap { ModelUsageSourceIdentity.replacedSnapshotHost($0.source) })
        events.removeAll { event in
            guard let host = providerMap[event.id] else { return false }
            return hosts.contains(host)
        }
        // Ledger rows are five-minute buckets per model, tens of thousands a month, and this
        // runs on every dashboard redraw. Cells need only tokens per host and routed vendor,
        // so rows merge per 15-minute slot: every zone offset and 2-hour row boundary falls
        // on one, so no row changes cell.
        var merged: [String: (host: ProviderID, start: Date, model: String, tokens: Double)] = [:]
        for row in rollups {
            guard let host = ModelUsageSourceIdentity.replacedSnapshotHost(row.source)
                    ?? (ModelUsageSourceIdentity.isHub(row.source) ? ModelUsageSourceIdentity.host(row.source) : nil) else { continue }
            let slot = floor(row.start.timeIntervalSince1970 / 900) * 900
            let key = "\(host.rawValue)|\(ModelUsageDisplayIdentity.provider(model: row.model, source: host.rawValue))|\(slot)"
            var value = merged[key] ?? (host, Date(timeIntervalSince1970: slot), row.model, 0)
            value.tokens += row.tokens.total
            merged[key] = value
        }
        for value in merged.values {
            let event = UsageEvent(timestamp: value.start, tokens: value.tokens, model: value.model, type: .bucket)
            providerMap[event.id] = value.host
            events.append(event)
        }
        self.allEvents = events
        self.eventToProvider = providerMap

        // 3. Pre-bucket the events by local day + 2-hour row, resolving each 15-minute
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

