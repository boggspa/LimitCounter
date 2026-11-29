import SwiftUI
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif






// MARK: - SnapshotStaleness

/// How stale a snapshot's `fetchedAt` is, used to escalate the "Updated …"
/// line from quiet tertiary text to a prominent amber/red warning. This is
/// what surfaces an iOS viewer that has fallen hours/days behind the Mac
/// publisher (CloudKit silent-push / background-refresh starvation) at a
/// glance. On macOS the app refreshes locally, so it effectively never trips.
enum SnapshotStaleness {
    case fresh
    case stale
    case veryStale

    static let staleThreshold: TimeInterval = 12 * 60 * 60      // 12 hours
    static let veryStaleThreshold: TimeInterval = 24 * 60 * 60  // 24 hours

    init(age: TimeInterval) {
        if age >= Self.veryStaleThreshold {
            self = .veryStale
        } else if age >= Self.staleThreshold {
            self = .stale
        } else {
            self = .fresh
        }
    }

    /// nil when fresh (keep the original quiet tertiary styling).
    var warningColor: Color? {
        switch self {
        case .fresh: return nil
        case .stale: return Color(hex: "#F59E0B")      // amber — matches meter severity
        case .veryStale: return Color(hex: "#DC2626")  // red — matches meter severity
        }
    }
}


// MARK: - updatedMetadataLabel

@ViewBuilder
func updatedMetadataLabel(_ text: String, staleness: SnapshotStaleness) -> some View {
    if let color = staleness.warningColor {
        HStack(spacing: 3) {
            Image(systemName: "clock.badge.exclamationmark")
            Text(text)
        }
        .foregroundStyle(color)
        .fontWeight(.semibold)
    } else {
        Text(text)
            .foregroundStyle(.tertiary)
    }
}

