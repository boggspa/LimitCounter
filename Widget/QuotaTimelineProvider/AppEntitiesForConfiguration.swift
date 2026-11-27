import WidgetKit
import SwiftUI
import AppIntents

// MARK: - App Entities for Configuration

@available(iOS 16.0, macOS 13.0, *)
public struct ProviderEntity: AppEntity {
    public let id: String
    public let displayName: String

    public static var typeDisplayRepresentation: TypeDisplayRepresentation = "Provider"
    public static var defaultQuery = ProviderQuery()

    public var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(displayName)")
    }

    public init(id: String, displayName: String) {
        self.id = id
        self.displayName = displayName
    }
}

@available(iOS 16.0, macOS 13.0, *)
public struct ProviderQuery: EntityQuery {
    public init() {}

    public func entities(for identifiers: [String]) async throws -> [ProviderEntity] {
        let store = QuotaSnapshotStore.shared
        let snapshots = store.loadSnapshots()
        return snapshots
            .filter { identifiers.contains($0.accountKey.rawValue) }
            .map { ProviderEntity(id: $0.accountKey.rawValue, displayName: $0.accountDisplayName) }
    }

    public func suggestedEntities() async throws -> [ProviderEntity] {
        let store = QuotaSnapshotStore.shared
        return store.loadSnapshots()
            .map { ProviderEntity(id: $0.accountKey.rawValue, displayName: $0.accountDisplayName) }
    }
}

@available(iOS 16.0, macOS 13.0, *)
public struct QuotaWindowEntity: AppEntity {
    public let id: String
    public let displayName: String
    public let providerID: String

    public static var typeDisplayRepresentation: TypeDisplayRepresentation = "Quota Window"
    public static var defaultQuery = QuotaWindowQuery()

    public var displayRepresentation: DisplayRepresentation {
        DisplayRepresentation(title: "\(displayName)")
    }

    public init(id: String, displayName: String, providerID: String) {
        self.id = id
        self.displayName = displayName
        self.providerID = providerID
    }
}

@available(iOS 16.0, macOS 13.0, *)
public struct QuotaWindowQuery: EntityQuery {
    public init() {}

    public func entities(for identifiers: [String]) async throws -> [QuotaWindowEntity] {
        let store = QuotaSnapshotStore.shared
        let snapshots = store.loadSnapshots()
        var results: [QuotaWindowEntity] = []
        for snapshot in snapshots {
            for window in snapshot.windows {
                let compositeID = "\(snapshot.accountKey.rawValue):\(window.label)"
                if identifiers.contains(compositeID) {
                    results.append(QuotaWindowEntity(id: compositeID, displayName: "\(snapshot.accountDisplayName): \(window.label)", providerID: snapshot.providerID.rawValue))
                }
            }
        }
        return results
    }

    public func suggestedEntities() async throws -> [QuotaWindowEntity] {
        let store = QuotaSnapshotStore.shared
        let snapshots = store.loadSnapshots()
        var results: [QuotaWindowEntity] = []
        for snapshot in snapshots {
            for window in snapshot.windows {
                let compositeID = "\(snapshot.accountKey.rawValue):\(window.label)"
                results.append(QuotaWindowEntity(id: compositeID, displayName: "\(snapshot.accountDisplayName): \(window.label)", providerID: snapshot.providerID.rawValue))
            }
        }
        return results
    }
}

@available(iOS 16.0, macOS 13.0, *)
public struct SelectQuotaIntent: WidgetConfigurationIntent {
    public static var title: LocalizedStringResource = "Custom Dashboard"
    public static var description = IntentDescription("Cherry-pick specific models or windows to monitor.")

    @Parameter(title: "Selected Metrics")
    public var metrics: [QuotaWindowEntity]?

    public init() {}

    public static var parameterSummary: some ParameterSummary {
        Summary("Show \(\.$metrics)")
    }
}

