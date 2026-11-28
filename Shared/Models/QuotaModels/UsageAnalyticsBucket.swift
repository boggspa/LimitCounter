import CryptoKit
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif


// MARK: - UsageAnalyticsBucket

public struct UsageAnalyticsBucket: Codable, Identifiable, Equatable, Hashable {
    public let id: String
    public let startDate: Date
    public let endDate: Date
    public let model: String?
    public let projectID: String?
    public let inputTokens: Double
    public let outputTokens: Double
    public let cachedInputTokens: Double
    public let requests: Double
    public let costUSD: Double?
    public let source: UsageAnalyticsSource
    public let note: String?

    public var totalTokens: Double {
        inputTokens + outputTokens + cachedInputTokens
    }

    public var hasUsage: Bool {
        totalTokens > 0 || requests > 0 || (costUSD ?? 0) > 0
    }

    public init(
        id: String? = nil,
        startDate: Date,
        endDate: Date,
        model: String? = nil,
        projectID: String? = nil,
        inputTokens: Double = 0,
        outputTokens: Double = 0,
        cachedInputTokens: Double = 0,
        requests: Double = 0,
        costUSD: Double? = nil,
        source: UsageAnalyticsSource,
        note: String? = nil
    ) {
        self.startDate = startDate
        self.endDate = endDate
        self.model = model
        self.projectID = projectID
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cachedInputTokens = cachedInputTokens
        self.requests = requests
        self.costUSD = costUSD
        self.source = source
        self.note = note
        self.id = id ?? Self.stableID(
            startDate: startDate,
            endDate: endDate,
            model: model,
            projectID: projectID,
            source: source,
            note: note
        )
    }

    private static func stableID(
        startDate: Date,
        endDate: Date,
        model: String?,
        projectID: String?,
        source: UsageAnalyticsSource,
        note: String?
    ) -> String {
        [
            source.rawValue,
            String(Int(startDate.timeIntervalSince1970)),
            String(Int(endDate.timeIntervalSince1970)),
            model ?? "all-models",
            projectID ?? "all-projects",
            note ?? ""
        ].joined(separator: "|")
    }
}

