import SwiftUI
import WidgetKit
#if os(macOS)
import AppKit
import UniformTypeIdentifiers
#elseif os(iOS)
import UIKit
#endif

// MARK: - ProviderHubUsageSourceRow


/// Provider Hub's usage ledger. Grants this app read access to Provider Hub's
/// state folder, where the permanent per-request usage ledger lives, so requests
/// routed through another account of a provider count on the activity heatmap.
struct ProviderHubUsageSourceRow: View {
    @State private var hasBookmark: Bool = ProviderHubBookmarkStore.hasBookmark
    @State private var lastErrorMessage: String?

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: hasBookmark ? "checkmark.seal.fill" : "shippingbox")
                    .font(.system(size: 18, weight: .semibold))
                    .foregroundStyle(hasBookmark ? Color.green : Color.secondary)

                VStack(alignment: .leading, spacing: 2) {
                    Text("Provider Hub")
                        .font(.system(size: 14, weight: .semibold))
                    Text(hasBookmark
                         ? "Connected - requests routed through Provider Hub count on the activity heatmap."
                         : "Not configured. Grant access to count the usage Provider Hub routes for you.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                Spacer()
            }

            HStack(spacing: 8) {
                Button(hasBookmark ? "Re-grant Access" : "Grant Access") {
                    grantAccess()
                }
                .buttonStyle(.bordered)

                if hasBookmark {
                    Button("Remove") {
                        ProviderHubBookmarkStore.clear()
                        hasBookmark = false
                        lastErrorMessage = nil
                    }
                    .buttonStyle(.bordered)
                    .tint(.red)
                }
            }

            if let lastErrorMessage {
                Text(lastErrorMessage)
                    .font(.caption)
                    .foregroundStyle(.red)
            }

            Text("Pick Provider Hub's folder at: ~/Library/Application Support/Provider Hub Preview")
                .font(.caption2)
                .foregroundStyle(.tertiary)
        }
        .padding(.vertical, 4)
    }

    private func grantAccess() {
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.title = "Grant access to Provider Hub data"
        panel.message = "Select Provider Hub's folder under ~/Library/Application Support/"
        panel.prompt = "Grant"
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        let defaultURL = ProviderHubBookmarkStore.suggestedStateFolder
        if FileManager.default.fileExists(atPath: defaultURL.path) {
            panel.directoryURL = defaultURL
        }

        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            if ProviderHubBookmarkStore.save(url: url) {
                hasBookmark = true
                lastErrorMessage = nil
            } else {
                lastErrorMessage = "Failed to save bookmark. Try selecting the folder again."
            }
        }
        #endif
    }
}

// MARK: - Credential Form

/// Which of the embedded browser sign-ins a provider's form has handed its
/// surface to. Each one is a page, not a sheet.
enum ProviderWebImportKind: String, Hashable {
    case cursor
    case kimi
    case ollama
    case mistral
    case metaWeb
    case museSubscription
    case cerebras
    case qwen
    case mimo
}
