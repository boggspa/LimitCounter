import Combine
import SwiftUI


// MARK: - ReorderPhantomChip

/// The look shared by card and block phantoms: the provider and account
/// being moved, on a raised glass chip.
struct ReorderPhantomChip: View {
    let providerID: ProviderID
    let title: String

    var body: some View {
        let accent = Color(hex: providerID.accentColorHex)
        HStack(spacing: 8) {
            Image(systemName: "line.3.horizontal")
                .font(.system(size: 9, weight: .semibold))
                .foregroundStyle(.secondary)
            ProviderBrandIconView(providerID: providerID, size: 18)
                .frame(width: 22, height: 22)
            Text(title)
                .font(.system(size: 13, weight: .bold))
                .lineLimit(1)
            Spacer(minLength: 0)
        }
        .padding(.horizontal, 12)
        .padding(.vertical, 9)
        .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 12, style: .continuous))
        .overlay {
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(accent.opacity(0.65), lineWidth: 1.2)
        }
    }
}


// MARK: - ReorderGripGlyph

/// The grip as a phantom shows it: the lines, without the gesture.
struct ReorderGripGlyph: View {
    var body: some View {
        Image(systemName: "line.3.horizontal")
            .font(.system(size: 8, weight: .semibold))
            .foregroundStyle(.primary)
            .frame(width: ReorderGrip.lineSlot.width, height: ReorderGrip.lineSlot.height)
    }
}


// MARK: - ReorderPhantomRow

/// A meter row lifted out of its stack.
struct ReorderPhantomRow<Content: View>: View {
    @ViewBuilder let content: Content

    var body: some View {
        content
            .padding(.horizontal, 6)
            .padding(.vertical, 4)
            .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
            .overlay {
                RoundedRectangle(cornerRadius: 8, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.18), lineWidth: 1)
            }
    }
}

