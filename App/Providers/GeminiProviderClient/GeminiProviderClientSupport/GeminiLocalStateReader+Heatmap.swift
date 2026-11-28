import Foundation

/// Reads local Gemini CLI history and metadata from the user's machine.
/// This is a no-API, user-controlled source that turns session files into
/// normalized usage snapshots.
///
/// Request Quotas (based on Gemini CLI documentation):
/// - OAuth Personal (Google account): 1,000 requests/day
/// - API Key (free tier): 250 requests/day (Flash model only)
/// - Vertex AI Express: varies by account

// MARK: - GeminiLocalStateReader (extension)

extension GeminiLocalStateReader {
    /// Aggregates per-message events into 2-hour heatmap buckets. One
    /// `.bucket` event per (date, 2-hour) window where any activity was
    /// observed, with summed tokens. Bounded at 12 × 30 = 360 events for
    /// the heatmap window — naturally fits within downstream caps. The
    /// model field is set to the most-represented model in the bucket so
    /// `guessProviderFromModel` resolves correctly when the heatmap
    /// renders. Same pattern as `ClaudeHeatmapEventBucketer`.
    func bucketGeminiHeatmapEvents(from events: [UsageEvent], now: Date) -> [UsageEvent] {
        let calendar = Calendar.current
        let horizon = now.addingTimeInterval(-30 * 24 * 60 * 60)

        struct BucketAcc {
            var tokens: Double = 0
            // Track per-model contributions so the dominant model wins
            // when the heatmap picks a representative event for the cell.
            var modelTokens: [String: Double] = [:]
        }

        var buckets: [Date: BucketAcc] = [:]

        for event in events where event.timestamp >= horizon {
            let bucketStart = geminiBucketStart(for: event.timestamp, calendar: calendar)
            var acc = buckets[bucketStart] ?? BucketAcc()
            let tokens = event.tokens ?? 0
            acc.tokens += tokens
            if let model = event.model, !model.isEmpty {
                acc.modelTokens[model, default: 0] += max(tokens, 1)
            }
            buckets[bucketStart] = acc
        }

        return buckets
            .map { bucketStart, acc -> UsageEvent in
                let dominantModel = acc.modelTokens.max(by: { $0.value < $1.value })?.key ?? "Gemini"
                return UsageEvent(
                    timestamp: bucketStart,
                    tokens: acc.tokens > 0 ? acc.tokens : nil,
                    model: dominantModel,
                    type: .bucket
                )
            }
            .sorted { $0.timestamp > $1.timestamp }
    }
    func geminiBucketStart(for date: Date, calendar: Calendar) -> Date {
        let dayStart = calendar.startOfDay(for: date)
        let hour = calendar.component(.hour, from: date)
        let bucketIndex = max(0, min(11, hour / 2))
        return calendar.date(byAdding: .hour, value: bucketIndex * 2, to: dayStart)
            ?? dayStart.addingTimeInterval(Double(bucketIndex * 2 * 3600))
    }
}
