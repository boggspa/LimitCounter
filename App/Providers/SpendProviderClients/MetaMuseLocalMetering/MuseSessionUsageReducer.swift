import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - MuseSessionUsageReducer

struct MuseSessionUsageReducer {
    private struct RunAccum {
        var inputTokens = 0.0
        var outputTokens = 0.0
        var cachedTokens = 0.0
        var reasoningTokens = 0.0
        var cacheReadTokens = 0.0
        var cacheWriteTokens = 0.0
        var durationMs = 0.0
        var model: String?
        var usageIds: [String] = []
        var hasCompletedCache = false
    }

    let museSessionId: String
    let logPath: String
    private var seenEnvelopeKeys = Set<String>()
    private var seenUsageKeys = Set<String>()
    private var byRunId: [String: RunAccum] = [:]
    private(set) var latestRecordedAt: Date?

    init(museSessionId: String, logPath: String) {
        self.museSessionId = museSessionId
        self.logPath = logPath
    }

    mutating func ingestLine(_ line: String) {
        let trimmed = line.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let data = trimmed.data(using: .utf8),
              let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return
        }
        ingestEnvelope(object)
    }

    /// `ingestLine` for a line's raw UTF-8, without building a String first.
    /// A line the parser rejects as it stands takes the String path, whose
    /// trimming and lossy decoding decide exactly as they always have.
    mutating func ingestLine(utf8 line: Data) {
        if let object = try? JSONSerialization.jsonObject(with: line) as? [String: Any] {
            ingestEnvelope(object)
        } else {
            ingestLine(String(decoding: line, as: UTF8.self))
        }
    }

    mutating func ingestEnvelope(_ envelope: [String: Any]) {
        let stream = envelope["stream"] as? [String: Any]
        let streamId = stringValue(stream?["id"]) ?? ""
        let sequence = finiteNumber(envelope["sequence"]).map { String(Int($0)) } ?? "0"
        let envelopeId = stringValue(envelope["id"])
        let dedupeKey = envelopeId ?? "\(streamId):\(sequence)"
        if seenEnvelopeKeys.contains(dedupeKey) { return }
        seenEnvelopeKeys.insert(dedupeKey)

        if let recorded = museRecordedAtDate(envelope["recorded_at"]) {
            if let previous = latestRecordedAt {
                latestRecordedAt = max(previous, recorded)
            } else {
                latestRecordedAt = recorded
            }
        }

        guard stringValue(envelope["payload_type"]) == "runtime.session",
              let payload = envelope["payload"] as? [String: Any],
              let event = payload["event"] as? [String: Any] else { return }

        let kind = stringValue(event["kind"])
        let runId = stringValue(payload["run_id"]) ?? "unknown"

        if kind == "goal_usage_attribution" {
            guard let record = event["record"] as? [String: Any],
                  stringValue(record["usage_family"]) == "provider",
                  let quantity = record["quantity"] as? [String: Any],
                  boolValue(quantity["reported"]) == true else { return }
            let usageId = stringValue(record["usage_id"]) ?? dedupeKey
            let usageKey = "\(logPath)::\(usageId)"
            if seenUsageKeys.contains(usageKey) { return }
            seenUsageKeys.insert(usageKey)

            var row = byRunId[runId] ?? RunAccum()
            row.inputTokens += nonNegative(finiteNumber(quantity["input_tokens"]))
            row.outputTokens += nonNegative(finiteNumber(quantity["output_tokens"]))
            row.cachedTokens += nonNegative(finiteNumber(quantity["cached_tokens"]))
            row.reasoningTokens += nonNegative(finiteNumber(quantity["reasoning_tokens"]))
            row.usageIds.append(usageId)
            byRunId[runId] = row
            return
        }

        if kind == "model_completed" {
            var row = byRunId[runId] ?? RunAccum()
            if let usage = event["usage"] as? [String: Any] {
                // Enrich only — tokens already counted from goal_usage_attribution.
                row.cacheReadTokens += nonNegative(finiteNumber(usage["cache_read_tokens"]))
                row.cacheWriteTokens += nonNegative(finiteNumber(usage["cache_write_tokens"]))
                row.hasCompletedCache = true
                if row.reasoningTokens <= 0 {
                    row.reasoningTokens = nonNegative(finiteNumber(usage["reasoning_tokens"]))
                }
            }
            row.durationMs += nonNegative(finiteNumber(event["duration_ms"]))
            if let model = stringValue(event["model"]) {
                row.model = model
            }
            byRunId[runId] = row
        }
    }

    func snapshot(rate: MuseModelRate? = nil) -> MuseMeterSnapshot {
        var inputTokens = 0.0
        var outputTokens = 0.0
        var cacheReadInputTokens = 0.0
        var cacheCreationInputTokens = 0.0
        var reasoningTokens = 0.0
        var durationMs = 0.0
        var model: String?
        var usageIds: [String] = []
        var anyCompletedCache = false
        var cachedTokensFallback = 0.0

        for row in byRunId.values {
            inputTokens += row.inputTokens
            outputTokens += row.outputTokens
            reasoningTokens += row.reasoningTokens
            durationMs += row.durationMs
            usageIds.append(contentsOf: row.usageIds)
            if let rowModel = row.model { model = rowModel }
            if row.hasCompletedCache {
                anyCompletedCache = true
                cacheReadInputTokens += row.cacheReadTokens
                cacheCreationInputTokens += row.cacheWriteTokens
            } else {
                cachedTokensFallback += row.cachedTokens
            }
        }
        if !anyCompletedCache, cachedTokensFallback > 0 {
            cacheReadInputTokens = cachedTokensFallback
        }

        let hasReported = !usageIds.isEmpty
        let estimatedCostUSD: Double? = {
            guard hasReported, let rate else { return nil }
            // Live Muse session metering: cacheCreation stays 0 (MuseUsage.ts).
            return MuseCostEstimator.estimateUSD(
                input: inputTokens,
                output: outputTokens,
                cacheRead: cacheReadInputTokens,
                cacheCreation: 0,
                rate: rate
            )
        }()

        return MuseMeterSnapshot(
            museSessionId: museSessionId,
            model: model,
            inputTokens: inputTokens,
            outputTokens: outputTokens,
            cacheReadInputTokens: cacheReadInputTokens,
            cacheCreationInputTokens: cacheCreationInputTokens,
            reasoningTokens: reasoningTokens,
            totalTokens: inputTokens + outputTokens,
            durationMs: durationMs,
            estimatedCostUSD: estimatedCostUSD,
            usageIds: usageIds,
            latestRecordedAt: latestRecordedAt
        )
    }

    private func stringValue(_ value: Any?) -> String? {
        guard let text = value as? String else { return nil }
        let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? nil : trimmed
    }

    private func finiteNumber(_ value: Any?) -> Double? {
        switch value {
        case let number as Double:
            return number.isFinite ? number : nil
        case let number as Int:
            return Double(number)
        case let number as NSNumber:
            let double = number.doubleValue
            return double.isFinite ? double : nil
        case let text as String:
            let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
            guard let double = Double(trimmed), double.isFinite else { return nil }
            return double
        default:
            return nil
        }
    }

    private func boolValue(_ value: Any?) -> Bool? {
        switch value {
        case let flag as Bool:
            return flag
        case let number as NSNumber:
            return number.boolValue
        default:
            return nil
        }
    }

    private func nonNegative(_ value: Double?) -> Double {
        guard let value, value.isFinite, value > 0 else { return 0 }
        return value
    }

    /// Muse `recorded_at` is microseconds since epoch.
    private func museRecordedAtDate(_ value: Any?) -> Date? {
        guard let raw = finiteNumber(value), raw > 0 else { return nil }
        return Date(timeIntervalSince1970: raw / 1_000_000)
    }
}

