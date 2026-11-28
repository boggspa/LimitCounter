import SwiftUI
import WidgetKit
#if os(macOS)
import AppKit
import UniformTypeIdentifiers
#elseif os(iOS)
import UIKit
#endif



// MARK: - ProviderCredentialView (extension)

extension ProviderCredentialView {
    /// Grants the sandboxed app permission to run the Muse launcher. The
    /// bookmark must cover the containing folder, not just the launcher: the
    /// `muse` script execs the versioned `muse-bin-*` binary beside it.
    func grantMuseCliAccess() {
        #if os(macOS)
        let panel = NSOpenPanel()
        panel.title = "Grant access to the Muse CLI"
        panel.message = "Select the folder containing the `muse` launcher (usually ~/.local/bin) so Limit Counter can read your subscription meters locally."
        panel.prompt = "Grant"
        // Folders only. The `muse` script execs the versioned `muse-bin-*`
        // binary beside it, so a file-scoped bookmark could not run it — and
        // allowing files lets a stray selection be granted instead of the
        // folder the user is browsing.
        panel.canChooseDirectories = true
        panel.canChooseFiles = false
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true

        let defaultURL = MuseCliBinaryLocator.defaultBinaryURL().deletingLastPathComponent()
        if FileManager.default.fileExists(atPath: defaultURL.path) {
            panel.directoryURL = defaultURL
        }

        // `begin`, never `runModal`: this view is hosted inside a sheet, and a
        // nested modal run loop there freezes SwiftUI layout and strands the
        // Powerbox panel behind the app. The security-scope dance stays inside
        // the completion handler so validation runs within the grant the panel
        // has just handed over.
        panel.begin { response in
            guard response == .OK, let url = panel.url else { return }
            // The panel returns the folder itself; a file only arrives if the
            // user dragged one in, in which case its folder is what we need.
            let folderURL = url.hasDirectoryPath ? url : url.deletingLastPathComponent()
            let didStartScope = folderURL.startAccessingSecurityScopedResource()
            defer { if didStartScope { folderURL.stopAccessingSecurityScopedResource() } }
            guard MuseCliBinaryLocator.binaryURL(within: folderURL) != nil else {
                importError = "No `muse` launcher was found in \(folderURL.lastPathComponent). Open the folder that contains the `muse` command (usually ~/.local/bin) and click Grant without selecting a file."
                showImportError = true
                return
            }
            guard let bookmarkData = try? folderURL.bookmarkData(
                options: .withSecurityScope,
                includingResourceValuesForKeys: nil,
                relativeTo: nil
            ) else {
                importError = "Could not create a security-scoped bookmark for that folder."
                showImportError = true
                return
            }

            var extraFields = storedExtraFields
            extraFields[SpendProviderCredentialField.museCliBookmark] = bookmarkData.base64EncodedString()
            guard saveCredentialWithExtraFields(extraFields) else { return }
            museCliGranted = true
            verifyMuseCliGrant(fields: extraFields)
        }
        #endif
    }
    /// Runs the probe straight after granting so the result is visible now
    /// rather than at the next ten-minute refresh — and so a sandbox or
    /// sign-in problem is reported instead of silently falling back.
    func verifyMuseCliGrant(fields: [String: String]) {
        #if os(macOS)
        isProbingMuseCli = true
        museCliProbeStatus = "Reading subscription meters from the Muse CLI…"
        Task {
            let reading = await MetaProviderClient.probeMuseCli(
                fields: fields,
                now: Date(),
                userInitiated: true
            )
            await MainActor.run {
                isProbingMuseCli = false
                guard let reading else {
                    museCliProbeStatus = "The CLI ran but reported no meters. Check that `muse` starts in Terminal and is signed in, then try again."
                    return
                }
                let current = reading.currentUsedPercent.map { "\(Int($0.rounded()))%" } ?? "—"
                let weekly = reading.weeklyUsedPercent.map { "\(Int($0.rounded()))%" } ?? "—"
                let plan = reading.planName ?? "Muse Code"
                museCliProbeStatus = "\(plan): current \(current), weekly \(weekly)"
            }
        }
        #endif
    }
}
