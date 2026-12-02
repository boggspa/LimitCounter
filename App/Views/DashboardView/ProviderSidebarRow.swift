import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
#if os(iOS)
import Photos
#endif


#if os(macOS)
// MARK: - ProviderSidebarRow

struct ProviderSidebarRow: View {
    let providerID: ProviderID
    let snapshot: QuotaSnapshot?
    let isVisible: Bool

    private var accent: Color { Color(hex: providerID.accentColorHex) }

    var body: some View {
        HStack(spacing: 9) {
            ProviderBrandIconView(providerID: providerID, size: 20)

            VStack(alignment: .leading, spacing: 1) {
                Text(providerID.displayName)
                    .font(.caption.weight(.bold))
                    .foregroundStyle(isVisible ? .white.opacity(0.88) : .secondary)

                Text(statusText)
                    .font(.system(size: 9, weight: .medium))
                    .foregroundStyle(.tertiary)
                    .lineLimit(1)
            }

            Spacer(minLength: 6)

            Circle()
                .fill(statusColor)
                .frame(width: 6, height: 6)
                .shadow(color: statusColor.opacity(isVisible ? 0.45 : 0), radius: 4)
        }
        .padding(.horizontal, 8)
        .padding(.vertical, 7)
        .background(Color.white.opacity(isVisible ? 0.032 : 0.018), in: RoundedRectangle(cornerRadius: 11, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 11, style: .continuous)
                .strokeBorder(Color.white.opacity(isVisible ? 0.075 : 0.035), lineWidth: 1)
        )
        .contentShape(RoundedRectangle(cornerRadius: 11, style: .continuous))
    }

    private var statusText: String {
        guard isVisible else { return "Hidden" }
        guard let snapshot else { return "No snapshot" }

        switch snapshot.fetchState {
        case .success:
            return snapshot.hasContent ? "Live data" : "No data"
        case .error:
            return "Update failed"
        case .notConfigured:
            return "Setup required"
        }
    }

    private var statusColor: Color {
        guard isVisible else { return .secondary.opacity(0.55) }
        guard let snapshot else { return .secondary.opacity(0.65) }

        switch snapshot.fetchState {
        case .success:
            return snapshot.hasContent ? accent : .secondary.opacity(0.70)
        case .error:
            return .red
        case .notConfigured:
            return Color(hex: "#F59E0B")
        }
    }
}
#endif
