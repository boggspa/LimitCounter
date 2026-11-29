import SwiftUI
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif



/// The account's label beside a provider title: "Work", never an email. Shown
/// only for accounts the user named, so a single-account card is unchanged.

// MARK: - ProviderCardTitleText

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

