import Charts
import SwiftUI


// MARK: - UsageAnalyticsInsightRow

struct UsageAnalyticsInsightRow: View {
    let insight: UsageAnalyticsInsight
    let accent: Color

    private var color: Color {
        switch insight.severity {
        case .info:
            return accent
        case .warning:
            return .yellow
        case .critical:
            return .red
        }
    }

    private var iconName: String {
        switch insight.kind {
        case .budgetStatus:
            return "gauge.with.dots.needle.67percent"
        case .projectedMonth:
            return "calendar.badge.clock"
        case .usageSpike:
            return "exclamationmark.triangle.fill"
        case .topModel:
            return "cpu.fill"
        }
    }

    var body: some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: iconName)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(color)
                .frame(width: 20, height: 20)
                .background(color.opacity(0.14), in: RoundedRectangle(cornerRadius: 6, style: .continuous))

            VStack(alignment: .leading, spacing: 3) {
                Text(insight.title)
                    .font(.caption.weight(.semibold))
                    .foregroundStyle(.primary)
                Text(insight.message)
                    .font(.caption2)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }

            Spacer(minLength: 0)
        }
        .padding(8)
        .background(Color.white.opacity(0.035), in: RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.white.opacity(0.065), lineWidth: 1)
        )
    }
}

