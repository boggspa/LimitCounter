import Foundation
import OSLog
import WidgetKit

/// Orchestrates fetching from all configured providers.
/// Writes results to QuotaSnapshotStore and triggers widget reload.
/// Main app only — never compiled into widget target.

// MARK: - ProviderSyncOutcome

struct ProviderSyncOutcome {
    let account: ProviderAccountKey
    let snapshot: QuotaSnapshot
    let errorMessage: String?
}

