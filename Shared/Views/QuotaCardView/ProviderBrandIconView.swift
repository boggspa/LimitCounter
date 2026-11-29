import SwiftUI
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif



// MARK: - ProviderBrandIconView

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

