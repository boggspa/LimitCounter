import SwiftUI
import Charts

/// Model-usage colours: TaskWraith's model-catalogue brand accents, neutral where it has none.

// MARK: - StackCard

/// The quota stacks' card: sections 14 pt apart on one glass card.
struct StackCard<Content: View>: View {
    let accent: Color
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 14) { content }
            .padding(14)
            .frame(maxWidth: .infinity, alignment: .leading)
            .glassCardBackground(accent: accent, cornerRadius: 16)
    }
}


// MARK: - StackDivider

struct StackDivider: View {
    var body: some View { Divider().overlay(Color.white.opacity(0.08)) }
}


// MARK: - StackSection

/// A stack section header: bold 13 pt title with a small caption on the right.
struct StackSection<Content: View>: View {
    let title: String
    let caption: String
    @ViewBuilder var content: Content
    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                Text(title).font(.system(size: 13, weight: .bold)).lineLimit(1)
                Spacer(minLength: 4)
                Text(caption).font(stackCaption).foregroundStyle(.secondary).monospacedDigit().lineLimit(1)
            }.padding(.bottom, 1)
            content
        }
    }
}


// MARK: - StackRow

/// A meter-row line: label, optional detail and a bold trailing value.
struct StackRow: View {
    let label: String
    var detail: String? = nil
    let value: String
    var valueColor: Color = .primary
    var body: some View {
        HStack(spacing: 8) {
            Text(label).font(.system(size: 11, weight: .semibold)).lineLimit(1).minimumScaleFactor(0.85)
            Spacer(minLength: 6)
            if let detail { Text(detail).font(.system(size: 10, weight: .medium)).foregroundStyle(.secondary).lineLimit(1) }
            Text(value).font(.system(size: 11, weight: .bold)).foregroundStyle(valueColor).monospacedDigit().lineLimit(1)
        }
    }
}

