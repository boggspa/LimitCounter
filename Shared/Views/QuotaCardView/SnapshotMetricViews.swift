import SwiftUI
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif


// MARK: - SnapshotMetricItem

public struct SnapshotMetricItem: Identifiable, Hashable {
    public let id: UUID
    public let title: String
    public let value: String
    public let subtitle: String?

    public init(
        id: UUID = UUID(),
        title: String,
        value: String,
        subtitle: String? = nil
    ) {
        self.id = id
        self.title = title
        self.value = value
        self.subtitle = subtitle
    }
}


// MARK: - SnapshotMetricListView

public struct SnapshotMetricListView: View {
    let items: [SnapshotMetricItem]
    let accentColor: Color

    public init(items: [SnapshotMetricItem], accentColor: Color) {
        self.items = items
        self.accentColor = accentColor
    }

    public var body: some View {
        VStack(spacing: 0) {
            ForEach(Array(items.enumerated()), id: \.element.id) { index, item in
                SnapshotMetricRow(item: item, accentColor: accentColor)

                if index < items.count - 1 {
                    Divider()
                        .overlay(Color.white.opacity(0.06))
                }
            }
        }
        .background(Color.white.opacity(0.032), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.white.opacity(0.065), lineWidth: 1)
        )
    }
}


// MARK: - SnapshotMetricRow

public struct SnapshotMetricRow: View {
    let item: SnapshotMetricItem
    let accentColor: Color

    public var body: some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            VStack(alignment: .leading, spacing: 2) {
                Text(item.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)

                if let subtitle = item.subtitle, !subtitle.isEmpty {
                    Text(subtitle)
                        .font(.caption2)
                        .foregroundStyle(.tertiary)
                }
            }

            Spacer(minLength: 8)

            Text(item.value)
                .font(.subheadline.weight(.semibold))
                .foregroundStyle(accentColor)
                .monospacedDigit()
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
    }
}

