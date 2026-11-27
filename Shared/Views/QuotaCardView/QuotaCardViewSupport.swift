import SwiftUI
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif

// MARK: - Support
public struct ProviderBrandIconView: View {
    let providerID: ProviderID
    let size: CGFloat

    public init(providerID: ProviderID, size: CGFloat = 22) {
        self.providerID = providerID
        self.size = size
    }

    private var accentColor: Color {
        Color(hex: providerID.accentColorHex)
    }

    public var body: some View {
        ZStack {
            if !iconUsesOriginalColors {
                RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                    .fill(accentColor.opacity(0.12))

                RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                    .strokeBorder(accentColor.opacity(0.18), lineWidth: 1)
            } else if providerID == .openai {
                // Codex special dark background for terminal icon
                RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                    .fill(Color.black.opacity(0.45))
                RoundedRectangle(cornerRadius: size * 0.28, style: .continuous)
                    .strokeBorder(Color.white.opacity(0.15), lineWidth: 1)
            }

            if usesLeadingBrandMark {
                icon
                    .resizable()
                    .renderingMode(.original)
                    .frame(
                        width: leadingBrandMarkHeight * leadingBrandImageAspectRatio,
                        height: leadingBrandMarkHeight
                    )
                    .frame(width: size, height: size, alignment: .leading)
                    .clipped()
            } else {
                icon
                    .resizable()
                    .renderingMode(iconUsesOriginalColors ? .original : .template)
                    .scaledToFit()
                    .padding(iconUsesOriginalColors ? 0 : size * 0.18)
                    .foregroundStyle(iconUsesOriginalColors ? .primary : accentColor)
                    .clipShape(RoundedRectangle(cornerRadius: size * 0.22, style: .continuous))
            }
        }
        .frame(width: size, height: size)
    }

    private var iconUsesOriginalColors: Bool {
        #if os(macOS)
        if providerID.appIconImage != nil { return true }
        #endif
        if bundledLogoImage != nil { return true }
        return false
    }

    private var usesLeadingBrandMark: Bool {
        providerID == .deepseek || providerID == .cerebras || providerID == .meta
            || providerID == .qwen || providerID == .mimo
    }

    private var leadingBrandMarkHeight: CGFloat {
        providerID == .deepseek ? size * 0.74 : size
    }

    private var leadingBrandImageAspectRatio: CGFloat {
        switch providerID {
        case .deepseek:
            return 1_024 / 217
        case .meta:
            return 1_024 / 237 // Official Meta wordmark (infinity loop + "Meta"), 1024×237 RGBA
        case .qwen:
            return 1_024 / 235 // Official Qwen wordmark, 1024×235 RGBA
        case .mimo:
            return 1_024 / 131 // Official Xiaomi MiMo wordmark, 1024×131 RGBA
        default:
            return 2_403 / 1_058
        }
    }

    private var icon: Image {
        #if os(macOS)
        if let nsImage = providerID.appIconImage {
            return Image(nsImage: nsImage)
        }
        #endif

        if let bundledLogoImage {
            #if os(macOS)
            return Image(nsImage: bundledLogoImage)
            #else
            return Image(uiImage: bundledLogoImage)
            #endif
        }

        return Image(systemName: providerID.iconName)
    }

    #if os(macOS)
    private var bundledLogoImage: NSImage? {
        if providerID == .openai { return nil } // Favor SF symbol for Codex consistency
        let assetName = providerID.bundledLogoAssetName
        guard !assetName.isEmpty else { return nil }
        return NSImage(named: assetName)
    }
    #elseif canImport(UIKit)
    private var bundledLogoImage: UIImage? {
        if providerID == .openai { return nil } // Favor SF symbol for Codex consistency
        return providerID.bundledLogoImage
    }
    #endif
}

public struct ProviderCardTitleText: View {
    let title: String
    let accentColor: Color

    public init(title: String, accentColor: Color) {
        self.title = title
        self.accentColor = accentColor
    }

    public var body: some View {
        Text(title)
            .font(.headline.weight(.semibold))
            .foregroundStyle(.white.opacity(0.92))
            .shadow(color: accentColor.opacity(0.18), radius: 6, x: 0, y: 0)
            .overlay {
                Text(title)
                    .font(.headline.weight(.semibold))
                    .foregroundStyle(accentColor.opacity(0.10))
                    .blur(radius: 0.6)
                    .offset(x: 0.3, y: 0.2)
                    .mask(
                        Text(title)
                            .font(.headline.weight(.semibold))
                    )
            }
    }
}

/// The account's label beside a provider title: "Work", never an email. Shown
/// only for accounts the user named, so a single-account card is unchanged.
public struct AccountLabelChip: View {
    let text: String
    let accent: Color

    public init(text: String, accent: Color) {
        self.text = text
        self.accent = accent
    }

    public var body: some View {
        Text(text)
            .font(.caption2.weight(.semibold))
            .lineLimit(1)
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .background(accent.opacity(0.18), in: Capsule(style: .continuous))
            .overlay(
                Capsule(style: .continuous)
                    .strokeBorder(accent.opacity(0.35), lineWidth: 0.8)
            )
            .foregroundStyle(.white.opacity(0.9))
            .accessibilityLabel("Account \(text)")
    }
}

/// How stale a snapshot's `fetchedAt` is, used to escalate the "Updated …"
/// line from quiet tertiary text to a prominent amber/red warning. This is
/// what surfaces an iOS viewer that has fallen hours/days behind the Mac
/// publisher (CloudKit silent-push / background-refresh starvation) at a
/// glance. On macOS the app refreshes locally, so it effectively never trips.
private enum SnapshotStaleness {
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

@ViewBuilder
private func updatedMetadataLabel(_ text: String, staleness: SnapshotStaleness) -> some View {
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

