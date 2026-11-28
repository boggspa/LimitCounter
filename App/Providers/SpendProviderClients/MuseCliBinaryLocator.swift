import Foundation
import CryptoKit
#if os(macOS)
import AppKit
import Darwin
import WebKit
#endif


// MARK: - MuseCliBinaryLocator

/// Locates the `muse` launcher. A user-granted bookmark wins; otherwise the
/// standard install path is tried, which works when the app is not sandboxed.
enum MuseCliBinaryLocator {
    static let defaultRelativePath = ".local/bin/muse"

    static func resolve(fields: [String: String]) -> (url: URL, stop: () -> Void)? {
        #if os(macOS)
        if let bookmarkBase64 = fields[SpendProviderCredentialField.museCliBookmark],
           let bookmarkData = Data(base64Encoded: bookmarkBase64) {
            var isStale = false
            if let url = try? URL(
                resolvingBookmarkData: bookmarkData,
                options: .withSecurityScope,
                bookmarkDataIsStale: &isStale
            ) {
                if isStale {
                    print("[MuseCliUsage] Muse CLI bookmark is stale; re-grant it in Settings")
                }
                let didStart = url.startAccessingSecurityScopedResource()
                if let binary = binaryURL(within: url) {
                    return (binary, { if didStart { url.stopAccessingSecurityScopedResource() } })
                }
                if didStart { url.stopAccessingSecurityScopedResource() }
            }
        }

        // Fall back to the standard install path when it is genuinely
        // runnable, the same way the Grok CLI probe resolves `~/.grok`. The
        // explicit grant above stays the preferred route and is how to point
        // the app at a launcher installed elsewhere.
        let fallback = defaultBinaryURL()
        if FileManager.default.fileExists(atPath: fallback.path) {
            return (fallback, {})
        }
        #endif
        return nil
    }

    /// Accepts either the launcher itself or a folder that contains it.
    ///
    /// Existence, not `isExecutableFile`: the sandbox denies the execute-bit
    /// check (`access(X_OK)`) even for a folder the user just granted through
    /// the open panel, so testing executability here rejects a launcher that
    /// is plainly present. Whether it actually runs is settled by launching
    /// it, which reports a real error.
    static func binaryURL(within url: URL) -> URL? {
        let fileManager = FileManager.default
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) else { return nil }
        if !isDirectory.boolValue {
            return url
        }
        for candidate in ["muse", "bin/muse", ".local/bin/muse"] {
            let candidateURL = url.appendingPathComponent(candidate)
            var candidateIsDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: candidateURL.path, isDirectory: &candidateIsDirectory),
               !candidateIsDirectory.boolValue {
                return candidateURL
            }
        }
        return nil
    }

    static func defaultBinaryURL() -> URL {
        let homePath = NSHomeDirectory()
        let realHome: String
        if let range = homePath.range(of: "/Library/Containers/") {
            realHome = String(homePath[..<range.lowerBound])
        } else {
            realHome = homePath
        }
        return URL(fileURLWithPath: realHome, isDirectory: true)
            .appendingPathComponent(defaultRelativePath)
    }
}

