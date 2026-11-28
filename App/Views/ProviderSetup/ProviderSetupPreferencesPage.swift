import SwiftUI

#if os(macOS)

/// The right-hand pane: one decision at a time, centred, with generous air.
/// It never shows a form dump — anything dense lives behind `Advanced`.

// MARK: - ProviderSetupPreferencesPage

/// Everything that is not a provider: refresh cadence, budgets, iCloud sync,
/// the shared TaskWraith grant and the raw-data inspector. It used to have a
/// window of its own.
struct ProviderSetupPreferencesPage: View {
    @ObservedObject var model: ProviderSetupModel

    var body: some View {
        SettingsView(isEmbedded: true)
    }
}


#endif
