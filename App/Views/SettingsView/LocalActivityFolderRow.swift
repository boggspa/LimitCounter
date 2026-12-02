#if os(macOS)
import AppKit
import SwiftUI

/// Token history can have a different folder from the account's quota credential.
enum LocalActivityFolder: String, CaseIterable, Identifiable {
    case antigravity, grok, mistral

    var id: Self { self }
    var source: LocalModelUsageSource {
        switch self {
        case .antigravity: return .antigravity
        case .grok: return .grok
        case .mistral: return .mistral
        }
    }
    var title: String {
        switch self {
        case .antigravity: return "Antigravity Desktop"
        case .grok: return "Grok Build CLI"
        case .mistral: return "Vibe Desktop"
        }
    }
    var relativePath: String {
        switch self {
        case .antigravity: return ".gemini/antigravity/brain"
        case .grok: return ".grok/sessions"
        case .mistral: return ".vibe/logs/session"
        }
    }
    var bookmarkKey: String { "localActivityFolder." + rawValue }

    func startAccess() -> URL? {
        guard let data = UserDefaults.standard.data(forKey: bookmarkKey),
              let url = SecurityScopedBookmarkResolver.resolvedSecurityScopedURL(from: data),
              url.startAccessingSecurityScopedResource() else { return nil }
        return url
    }
}

struct LocalActivityFolderRow: View {
    let folder: LocalActivityFolder
    @EnvironmentObject private var appState: AppStateStore
    @State private var error: String?
    @AppStorage private var bookmark: Data?

    init(folder: LocalActivityFolder) {
        self.folder = folder
        _bookmark = AppStorage(folder.bookmarkKey)
    }

    var body: some View {
        HStack {
            VStack(alignment: .leading, spacing: 3) {
                Text(folder.title)
                Text(error ?? "~/\(folder.relativePath)")
                    .font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            Button(bookmark == nil ? "Choose Folder…" : "Change Folder…") {
                let panel = NSOpenPanel()
                panel.canChooseFiles = false
                panel.canChooseDirectories = true
                panel.showsHiddenFiles = true
                panel.message = "Choose the local usage folder for \(folder.title)."
                panel.directoryURL = CredentialImportService.detectedHomeDirectory()?.appendingPathComponent(folder.relativePath)
                panel.begin { response in
                    guard response == .OK, let url = panel.url else { return }
                    guard let data = CredentialImportService.makeSecurityScopedBookmarkData(for: url) else {
                        error = "Folder access could not be saved."
                        return
                    }
                    bookmark = data
                    error = nil
                    Task {
                        await appState.modelUsageTask?.value
                        appState.refreshModelUsage()
                    }
                }
            }
            if bookmark != nil {
                Button("Disconnect") { bookmark = nil; error = nil }
            }
        }
    }
}
#endif
