import SwiftUI
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif




/// How stale a snapshot's `fetchedAt` is, used to escalate the "Updated …"
/// line from quiet tertiary text to a prominent amber/red warning. This is
/// what surfaces an iOS viewer that has fallen hours/days behind the Mac
/// publisher (CloudKit silent-push / background-refresh starvation) at a
/// glance. On macOS the app refreshes locally, so it effectively never trips.

// MARK: - AccountLabelChip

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

