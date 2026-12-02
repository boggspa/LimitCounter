import Foundation

















/// TaskWraith's model-catalogue branding, mirrored from AGBench's iOS twin of its
/// renderer (`TaskWraithUI/Theme.providerAccentHex`, `TaskWraithKit/OllamaDisplayBrands`
/// and `PiBrandTable`, which pin `src/renderer/src/styles/theme.css`) as of 2026-09-24.
/// A record wears the accent of the brand that served its model: a Pi or OpenRouter
/// route its upstream, with OpenRouter's resold namespaces and its anonymous `stealth`
/// preview slot overridden; an Ollama model its maker; anything else its runtime
/// provider. A brand TaskWraith has no accent for gets none rather than a borrowed one.

// MARK: - ModelUsageAggregation

nonisolated enum ModelUsageAggregation {
    /// Bump when bucketing, retention or pricing semantics change so cached rollups are rebuilt.
    static let version = 3
    static let fineResolutionAge: TimeInterval = 90 * 86400
    static let retention: TimeInterval = 366 * 86400

    /// Resolution and retention boundaries advance a whole UTC day at a time, so rollups
    /// stay constant between midnights unless the ledger changes or a future call arrives.
    static func dayStart(_ now: Date) -> Date { Date(timeIntervalSince1970: floor(now.timeIntervalSince1970 / 86400) * 86400) }
    static func retentionStart(_ now: Date) -> Date { dayStart(now).addingTimeInterval(-retention) }

    static func bucketStart(_ date: Date, now: Date) -> (Date, Int) {
        let seconds = date >= dayStart(now).addingTimeInterval(-fineResolutionAge) ? 300 : 3600
        return (Date(timeIntervalSince1970: floor(date.timeIntervalSince1970 / Double(seconds)) * Double(seconds)), seconds)
    }

    /// Where TaskWraith's runs of a provider are also transcribed call by call: Claude,
    /// Gemini and Grok CLIs write to the user's own folders, while TaskWraith keeps Codex
    /// and Kimi in private homes indexed as its own transcripts. From a key's earliest
    /// transcript call on, run records of that provider are dropped as duplicates; before
    /// it, or with no transcript source connected, they are the only record and are kept.
    /// Mistral Vibe logs whole sessions of its own few models, while TaskWraith also ran
    /// other Mistral models outside Vibe, so Mistral coverage is per model.
    static func coverageKey(ofRunsFrom provider: String, model: String) -> String? {
        switch provider {
        case "claude", "gemini", "grok": return provider
        case "codex", "kimi": return "\(LocalModelUsageSource.taskwraith.rawValue):\(provider)"
        case "mistral": return "mistral:\(model)"
        default: return nil
        }
    }

    /// The coverage a per-call transcript record provides, if any.
    static func coverageKey(of call: ModelUsageCall) -> String? {
        switch call.source {
        case "claude", "gemini", "grok": return call.source
        case "mistral": return "mistral:\(call.model)"
        case LocalModelUsageSource.taskwraith.rawValue where call.calls != 0:
            return call.model.split(separator: "/").first.map { "\(call.source):\($0)" }
        default: return nil
        }
    }

    /// The coverage that would make a TaskWraith run record a duplicate, if any.
    static func coverageKey(ofRun call: ModelUsageCall) -> String? {
        let parts = call.model.split(separator: "/", maxSplits: 1)
        guard call.source == LocalModelUsageSource.taskwraith.rawValue, call.calls == 0, let provider = parts.first else { return nil }
        return coverageKey(ofRunsFrom: String(provider), model: parts.count > 1 ? String(parts[1]) : "")
    }

    /// Each record is priced on its own before it joins a bucket, so an aggregate can
    /// never cross a per-prompt tier that none of its calls reached.
    static func add(_ call: ModelUsageCall, now: Date, into result: inout [String: ModelUsageRollup],
                    rates: inout [String: ModelRate?]) {
        guard call.tokens.isValid, call.tokens.total > 0, call.calls >= 0, call.timestamp <= now,
              call.timestamp >= retentionStart(now) else { return }
        let (start, seconds) = bucketStart(call.timestamp, now: now)
        var row = ModelUsageRollup(source: call.source, model: call.model, start: start, seconds: seconds, inferred: call.inferred)
        row = result[row.id] ?? row
        let weight = call.continuesRun ? 0 : max(1, call.calls)
        row.tokens.add(call.tokens); row.requests += weight
        if call.calls == 0 && !call.continuesRun { row.runs += 1 }
        // A pass meets each model thousands of times; resolve it once (misses included).
        let rateModel = call.rateModel ?? call.model, key = "\(call.source)|\(rateModel)"
        let rate: ModelRate?
        if let known = rates[key] { rate = known } else {
            rate = ModelRateCatalog.resolve(source: call.source, model: rateModel)
            rates[key] = rate
        }
        if let cost = rate?.costRange(call.tokens, calls: call.calls) {
            if cost.exact {
                row.estimatedUSD += cost.low; row.pricedTokens += call.tokens.total; row.pricedRequests += weight
            } else {
                row.rangeLowUSD += cost.low; row.rangeHighUSD += cost.high; row.rangedTokens += call.tokens.total
            }
        }
        result[row.id] = row
    }
}

