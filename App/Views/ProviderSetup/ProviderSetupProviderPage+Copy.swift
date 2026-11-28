import SwiftUI

#if os(macOS)

/// The right-hand pane: one decision at a time, centred, with generous air.
/// It never shows a form dump — anything dense lives behind `Advanced`.

// MARK: - ProviderSetupProviderPage

/// A configured provider answers one question — "is it working?" — in three
/// lines. Everything else is reachable but invisible until asked for.
extension ProviderSetupProviderPage {

    var headline: String {
        switch model.health(for: providerID) {
        case .connected:
            return "\(providerID.displayName) is connected"
        case .autoDetected:
            return "\(providerID.displayName) is on this Mac"
        case .needsAttention:
            return "\(providerID.displayName) needs attention"
        case .notSetUp:
            return "Set up \(providerID.displayName)"
        }
    }
    var bodyCopy: String {
        switch model.health(for: providerID) {
        case .connected:
            return "Limit Counter is reading your usage. Nothing else is needed."
        case .autoDetected:
            return "Limit Counter can read your usage straight from files already on this Mac. Nothing leaves your Mac."
        case .needsAttention(let message):
            return message
        case .notSetUp:
            return ProviderSetupPolicy.importCopy(for: providerID).helpText
        }
    }
    var primaryLabel: String {
        switch model.health(for: providerID) {
        case .connected: return "Open settings"
        case .autoDetected: return "Allow access"
        case .needsAttention: return "Reconnect"
        case .notSetUp: return "Set up"
        }
    }
    func bannerBelongsHere(_ banner: ProviderSetupBanner) -> Bool {
        switch banner {
        case .saved(let id): return id == providerID
        case .error(let id, _): return id == nil || id == providerID
        }
    }
    @ViewBuilder
    func bannerView(_ banner: ProviderSetupBanner) -> some View {
        switch banner {
        case .saved:
            Label("Saved", systemImage: "checkmark.circle.fill")
                .font(.footnote)
                .foregroundStyle(.green)
        case .error(_, let message):
            Text(message)
                .font(.footnote)
                .foregroundStyle(Color(hex: "#F87171"))
                .multilineTextAlignment(.center)
                .frame(maxWidth: 380)
                .fixedSize(horizontal: false, vertical: true)
        }
    }
}

#endif
