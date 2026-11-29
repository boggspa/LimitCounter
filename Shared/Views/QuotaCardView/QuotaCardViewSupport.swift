import SwiftUI
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif






@ViewBuilder
func headerMetadataLine(plan: String?, updatedAt: Date) -> some View {
    let updatedText = "Updated \(updatedAt.relativeString)"
    let staleness = SnapshotStaleness(age: Date().timeIntervalSince(updatedAt))

    if let plan, !plan.isEmpty {
        HStack(spacing: 4) {
            Text(plan)
                .foregroundStyle(.secondary)
            Text("-")
                .foregroundStyle(.tertiary)
            updatedMetadataLabel(updatedText, staleness: staleness)
        }
        .font(.caption.weight(.medium))
        .lineLimit(1)
        .minimumScaleFactor(0.78)
    } else {
        updatedMetadataLabel(updatedText, staleness: staleness)
            .font(.caption2.weight(.medium))
            .lineLimit(1)
            .minimumScaleFactor(0.78)
    }
}

/// "1 reset banked · expires in 2h" — a provider-reported reset the user can
/// redeem. Shown wherever the provider's meters are, so an expiring reset is
/// never a surprise.
struct BankedResetPill: View {
    let text: String
    let accent: Color
    let compact: Bool

    var body: some View {
        HStack(spacing: 3) {
            Image(systemName: "ticket")
                .font(.system(size: compact ? 8 : 9, weight: .bold))
            Text(text)
                .font(.system(size: compact ? 9 : 10, weight: .bold, design: .rounded))
                .monospacedDigit()
                .lineLimit(1)
                .minimumScaleFactor(0.8)
        }
        .foregroundStyle(accent)
        .padding(.horizontal, compact ? 5 : 6)
        .padding(.vertical, compact ? 1 : 2)
        .background(accent.opacity(0.16), in: Capsule(style: .continuous))
        .accessibilityLabel("Usage limit reset banked: \(text)")
    }
}

