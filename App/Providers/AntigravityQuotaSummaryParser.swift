import Foundation





/// Autonomous Antigravity quota refresh cadence (minutes): 4 → 7 → 16 → 3 → 21 → loop.

// MARK: - AntigravityQuotaSummaryParser

nonisolated enum AntigravityQuotaSummaryParser {
    private struct Response: Decodable {
        let groups: [Group]
    }

    private struct Group: Decodable {
        let buckets: [Bucket]
    }

    private struct Bucket: Decodable {
        let bucketId: String
        let displayName: String?
        let remainingFraction: Double
        let resetTime: String?
    }

    static func parse(
        _ data: Data,
        planName: String?
    ) throws -> AntigravityUsageObservation? {
        let response = try JSONDecoder().decode(Response.self, from: data)
        let buckets = response.groups.flatMap(\.buckets)

        let trackedBuckets = buckets.compactMap(AntigravityBucketCandidate.init)

        guard trackedBuckets.contains(where: { $0.family == .gemini && $0.windowKind == .session }),
              trackedBuckets.contains(where: { $0.family == .gemini && $0.windowKind == .weekly }) else {
            return nil
        }

        let hasDedicatedClaudeOrGPTBuckets = trackedBuckets.contains {
            $0.family == .claude || $0.family == .gpt
        }
        let activeCandidates = trackedBuckets.filter {
            $0.family != .combined3P || !hasDedicatedClaudeOrGPTBuckets
        }

        let windows = activeCandidates.compactMap { candidate in
            makeWindow(
                from: candidate.bucket,
                label: candidate.label,
                kind: candidate.windowKind
            ).map { candidate.windowOrdered($0) }
        }
        .sorted { lhs, rhs in
            if lhs.order != rhs.order { return lhs.order < rhs.order }
            return lhs.window.label < rhs.window.label
        }
        .map(\.window)

        let ordered = windows
        guard ordered.count >= 2 else { return nil }

        return AntigravityUsageObservation(
            planName: planName?.trimmingCharacters(in: .whitespacesAndNewlines).nilIfEmpty,
            windows: ordered
        )
    }

    private struct AntigravityBucketCandidate {
        enum Family {
            case gemini
            case argon
            case claude
            case gpt
            case combined3P
        }

        let bucket: Bucket
        let label: String
        let family: Family
        let windowKind: QuotaWindowKind
        let familyOrder: Int
        let windowOrder: Int

        init?(bucket: Bucket) {
            let normalized = bucket.bucketId.lowercased()
            guard let delimiter = normalized.lastIndex(of: "-") else { return nil }
            let family = String(normalized[..<delimiter])
            let window = String(normalized[normalized.index(after: delimiter)...])
            let isFiveHour = window == "5h"
            let isWeekly = window == "weekly"
            guard isFiveHour || isWeekly else { return nil }

            let windowKind: QuotaWindowKind = isFiveHour ? .session : .weekly
            let windowOrder = isFiveHour ? 0 : 1

            let (familyType, familyOrder, familyLabel): (Family, Int, String)
            switch family {
            case "gemini":
                (familyType, familyOrder, familyLabel) = (.gemini, 0, "Gemini")
            case "gemini-argon-wtu" where isWeekly:
                (familyType, familyOrder, familyLabel) = (.argon, 4, "Gemini 4 Argon")
            case "claude":
                (familyType, familyOrder, familyLabel) = (.claude, 1, "Claude")
            case "gpt":
                (familyType, familyOrder, familyLabel) = (.gpt, 2, "GPT")
            case "3p":
                (familyType, familyOrder, familyLabel) = (.combined3P, 3, "Claude/GPT")
            default:
                return nil
            }

            self.bucket = bucket
            self.label = "\(familyLabel) \(isFiveHour ? "5H" : "Weekly")"
            self.family = familyType
            self.windowKind = windowKind
            self.familyOrder = familyOrder
            self.windowOrder = windowOrder
        }

        func windowOrdered(_ window: QuotaWindow) -> OrderedWindow {
            OrderedWindow(window: window, order: familyOrder * 2 + windowOrder)
        }
    }

    private struct OrderedWindow {
        let window: QuotaWindow
        let order: Int
    }

    private static func makeWindow(
        from bucket: Bucket,
        label: String,
        kind: QuotaWindowKind
    ) -> QuotaWindow? {
        guard bucket.remainingFraction.isFinite,
              (-0.000_001...1.000_001).contains(bucket.remainingFraction) else {
            return nil
        }

        let remaining = min(max(bucket.remainingFraction, 0), 1)
        let usedPercent = (1 - remaining) * 100
        // protobuf `Timestamp` JSON carries fractional digits whenever its
        // nanos are non-zero, which a bare formatter rejects.
        let resetDate = bucket.resetTime.flatMap { ISO8601Timestamp.date(from: $0) }

        return QuotaWindow(
            label: label,
            windowKind: kind,
            used: usedPercent,
            total: 100,
            resetDate: resetDate,
            unit: "%",
            subtitle: "Official Antigravity quota - \(compactPercent(remaining * 100))% remaining"
        )
    }

    private static func compactPercent(_ value: Double) -> String {
        value.rounded() == value ? String(Int(value)) : String(format: "%.1f", value)
    }
}

