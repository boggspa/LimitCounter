import SwiftUI

// MARK: - Quota Card Sections

/// Caption-headed content block used by the Codex cards.
func supplementalSection<Content: View>(
    title: String,
    @ViewBuilder content: () -> Content
) -> some View {
    VStack(alignment: .leading, spacing: 6) {
        Text(title)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(.secondary)

        content()
    }
}
