import Foundation

/// Compact history shared with the Activity widget. Slots preserve every local
/// two-hour boundary, including time zones with half-hour and quarter-hour offsets.
nonisolated struct ActivityHeatmapHistory: Codable {
    enum Coverage: String, Codable { case provider, interval, additional }
    struct Slot: Codable {
        var host: ProviderID
        var model: String
        var start: Date
        var tokens: Double
        var coverage: Coverage
    }
    var slots: [Slot] = []
    static let filename = "activity-heatmap-v1.json"

    static func loadForWidget() -> Self {
        guard let root = FileManager.default.containerURL(forSecurityApplicationGroupIdentifier: "group.com.chrisizatt.LLMUsageCounter"),
              let data = try? Data(contentsOf: root.appendingPathComponent("ModelUsage").appendingPathComponent(filename)),
              let history = try? JSONDecoder().decode(Self.self, from: data) else { return Self() }
        return history
    }

    private struct Interval: Hashable {
        let host: ProviderID
        let slot: Int
        let model: String
        init(_ host: ProviderID, _ date: Date, _ model: String?) {
            self.host = host
            slot = Int(floor(date.timeIntervalSince1970 / 900))
            let name = model?.lowercased() ?? ""
            self.model = host == .grok && name.hasSuffix("-build") ? String(name.dropLast(6)) : name
        }
    }

    /// Codex and Claude's request history supersedes their card copies. The
    /// desktop/CLI sources cover part of a card, so its other intervals still count.
    /// Hub requests have already been matched against the ledger during ingestion.
    @MainActor
    func activity(snapshots: [QuotaSnapshot], now: Date, calendar: Calendar = .current) -> (events: [UsageEvent], hosts: [UUID: ProviderID]) {
        let cutoff = calendar.date(byAdding: .day, value: -29, to: calendar.startOfDay(for: now)) ?? now
        let recent = slots.filter { $0.start >= cutoff && $0.start <= now && $0.tokens > 0 }
        let coveredHosts = Set(recent.filter { $0.coverage == .provider }.map(\.host))
        var coveredIntervals = Set<Interval>()
        for slot in recent where slot.coverage == .interval {
            coveredIntervals.insert(Interval(slot.host, slot.start, slot.model))
            coveredIntervals.insert(Interval(slot.host, slot.start, nil))
        }
        var hosts: [UUID: ProviderID] = [:]
        for snapshot in snapshots {
            let host = snapshot.providerID == .codexTelemetry ? ProviderID.openai : snapshot.providerID
            for event in snapshot.events { hosts[event.id] = host }
        }
        var events = UsageEventDeduplicator.flatten(snapshots).filter { event in
            guard event.timestamp >= cutoff, event.timestamp <= now, let host = hosts[event.id] else { return false }
            if coveredHosts.contains(host) { return false }
            let model = event.model?.lowercased() == host.rawValue ? nil : event.model
            return (event.tokens ?? 0) <= 0 || !coveredIntervals.contains(Interval(host, event.sessionStart ?? event.timestamp, model))
        }
        for slot in recent {
            let event = UsageEvent(timestamp: slot.start, tokens: slot.tokens, model: slot.model, type: .bucket)
            hosts[event.id] = slot.host
            events.append(event)
        }
        return (events, hosts)
    }
}
