import SwiftUI
#if canImport(UIKit)
import UIKit
#endif
#if os(iOS)
import Photos
#endif


// MARK: - UsageAlertToastView

struct UsageAlertToastView: View {
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var celebrationIsActive = false

    let alert: CloudAlertPayload
    let pendingCount: Int
    let onOpen: () -> Void
    let onDismiss: () -> Void

    private var accent: Color {
        Color(hex: alert.providerID.accentColorHex)
    }

    private var badgeTitle: String {
        alert.badgeTitle
    }

    var body: some View {
        GlassCardContainer(style: .hud, accent: accent, cornerRadius: 16) {
            HStack(alignment: .top, spacing: 10) {
                ProviderBrandIconView(providerID: alert.providerID, size: 28)

                Button(action: onOpen) {
                    VStack(alignment: .leading, spacing: 5) {
                        HStack(alignment: .firstTextBaseline, spacing: 6) {
                            Text(alert.title)
                                .font(.caption.weight(.bold))
                                .foregroundStyle(.white.opacity(0.94))
                                .lineLimit(1)
                                .minimumScaleFactor(0.82)

                            Spacer(minLength: 8)

                            Text(badgeTitle)
                                .font(.system(size: 9, weight: .bold))
                                .foregroundStyle(accent)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 2)
                                .background(accent.opacity(0.14), in: Capsule(style: .continuous))
                        }

                        if let windowLabel = alert.windowLabel, !windowLabel.isEmpty {
                            Text(windowLabel)
                                .font(.caption2.weight(.semibold))
                                .foregroundStyle(accent)
                                .lineLimit(1)
                        }

                        Text(alert.body)
                            .font(.caption2)
                            .foregroundStyle(.secondary)
                            .lineLimit(3)
                            .fixedSize(horizontal: false, vertical: true)

                        HStack(spacing: 7) {
                            Image(systemName: "clock")
                                .font(.system(size: 9, weight: .semibold))
                            Text("Noticed \(alert.createdAt.relativeString)")
                                .font(.system(size: 10, weight: .semibold))

                            if pendingCount > 1 {
                                Text("+\(pendingCount - 1)")
                                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                                    .foregroundStyle(.white)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1)
                                    .background(accent.opacity(0.24), in: Capsule(style: .continuous))
                            }
                        }
                        .foregroundStyle(.tertiary)
                    }
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)

                Button(action: onDismiss) {
                    Image(systemName: "xmark")
                        .font(.system(size: 10, weight: .bold))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 24)
                        .background(Color.white.opacity(0.055), in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                }
                .buttonStyle(.plain)
                .accessibilityLabel("Dismiss reset alert")
            }
        }
        .frame(maxWidth: 360, alignment: .topTrailing)
        .overlay {
            if alert.kind.isUsageReset {
                ResetCelebrationEffect(
                    accent: accent,
                    reduceMotion: reduceMotion,
                    isAnimated: celebrationIsActive
                )
            }
        }
        .shadow(color: accent.opacity(0.30), radius: 22, y: 8)
        .task(id: alert.signature) {
            let remaining = 12 - Date().timeIntervalSince(alert.createdAt)
            guard !reduceMotion, remaining > 0 else {
                celebrationIsActive = false
                return
            }

            celebrationIsActive = true
            try? await Task.sleep(for: .seconds(remaining))
            guard !Task.isCancelled else { return }
            celebrationIsActive = false
        }
    }
}

