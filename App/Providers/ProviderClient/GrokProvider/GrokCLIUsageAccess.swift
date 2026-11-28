import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif

// MARK: - Grok Provider

/// Mirrors TaskWraith's `GrokUsageSnapshot` bridge shape.
///
/// The bridge originally reported the older SuperGrok subscription-credit
/// meter (`creditsUsedPercent`). Grok's `/usage` screen now reports a weekly
/// quota, so the decoder accepts both the new weekly fields and the legacy
/// credit fields until every installed TaskWraith build has moved over.
// MARK: - GrokCLIUsageAccess

#if os(macOS)
struct GrokCLIUsageAccess {
    let rootURL: URL
    let binaryURL: URL
    let stop: () -> Void

    static func resolve(credentials: ProviderCredential?) -> GrokCLIUsageAccess? {
        if let bookmarkData = credentialBookmarkData(credentials),
           let scoped = resolveBookmark(bookmarkData) {
            let rootURL = normalizedGrokRootURL(from: scoped.url)
            if let binaryURL = findGrokBinary(in: rootURL) {
                return GrokCLIUsageAccess(rootURL: rootURL, binaryURL: binaryURL, stop: scoped.stop)
            }
            scoped.stop()
        }

        if let endpoint = credentials?.normalizedCustomEndpoint {
            let rootURL = normalizedGrokRootURL(from: URL(fileURLWithPath: endpoint))
            let didStart = rootURL.startAccessingSecurityScopedResource()
            if let binaryURL = findGrokBinary(in: rootURL) {
                return GrokCLIUsageAccess(rootURL: rootURL, binaryURL: binaryURL) {
                    if didStart {
                        rootURL.stopAccessingSecurityScopedResource()
                    }
                }
            }
            if didStart {
                rootURL.stopAccessingSecurityScopedResource()
            }
        }

        if let home = detectedHomeDirectory() {
            let rootURL = home.appendingPathComponent(".grok")
            if let binaryURL = findGrokBinary(in: rootURL) {
                return GrokCLIUsageAccess(rootURL: rootURL, binaryURL: binaryURL, stop: {})
            }
        }

        return nil
    }

    private static func credentialBookmarkData(_ credentials: ProviderCredential?) -> Data? {
        if let bookmarkData = credentials?.bookmarkData {
            return bookmarkData
        }
        guard let bookmarkBase64 = credentials?.extraFields?["bookmarkData"] else {
            return nil
        }
        return Data(base64Encoded: bookmarkBase64)
    }

    private static func resolveBookmark(_ bookmarkData: Data) -> (url: URL, stop: () -> Void)? {
        var isStale = false
        guard let url = try? URL(
            resolvingBookmarkData: bookmarkData,
            options: .withSecurityScope,
            bookmarkDataIsStale: &isStale
        ) else {
            return nil
        }

        if isStale {
            print("[GrokCLIUsage] Grok folder bookmark is stale; re-importing ~/.grok is recommended")
        }

        let didStart = url.startAccessingSecurityScopedResource()
        return (url, {
            if didStart {
                url.stopAccessingSecurityScopedResource()
            }
        })
    }

    private static func normalizedGrokRootURL(from selectedURL: URL) -> URL {
        let fileManager = FileManager.default
        let resourceValues = try? selectedURL.resourceValues(forKeys: [.isDirectoryKey])
        let isDirectory = resourceValues?.isDirectory ?? selectedURL.hasDirectoryPath

        if isDirectory {
            if selectedURL.lastPathComponent == "bin" || selectedURL.lastPathComponent == "downloads" {
                return selectedURL.deletingLastPathComponent()
            }
            return selectedURL
        }

        let parent = selectedURL.deletingLastPathComponent()
        if parent.lastPathComponent == "bin" || parent.lastPathComponent == "downloads" {
            return parent.deletingLastPathComponent()
        }

        if fileManager.fileExists(atPath: parent.appendingPathComponent("bin/grok").path) {
            return parent
        }
        return parent
    }

    private static func findGrokBinary(in rootURL: URL) -> URL? {
        let fileManager = FileManager.default
        let binURL = rootURL.appendingPathComponent("bin/grok")
        if fileManager.fileExists(atPath: binURL.path) || fileManager.isExecutableFile(atPath: binURL.path) {
            return binURL
        }

        let downloadsURL = rootURL.appendingPathComponent("downloads")
        guard let candidates = try? fileManager.contentsOfDirectory(
            at: downloadsURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return nil
        }

        return candidates
            .filter { $0.lastPathComponent.hasPrefix("grok-") }
            .sorted { lhs, rhs in
                let lhsRank = grokDownloadRank(lhs.lastPathComponent)
                let rhsRank = grokDownloadRank(rhs.lastPathComponent)
                if lhsRank != rhsRank { return isNewerVersion(lhsRank, than: rhsRank) }
                return lhs.lastPathComponent > rhs.lastPathComponent
            }
            .first { fileManager.isExecutableFile(atPath: $0.path) }
    }

    /// Sort key for a Grok download name, newest first.
    ///
    /// Comparing the names as strings picks the wrong binary as soon as a
    /// version reaches two digits: `grok-1.0.9` outranks `grok-1.0.40`
    /// lexically, so a stale CLI would be preferred indefinitely and the user
    /// would see it as the provider simply not improving. Splitting the dotted
    /// version into numbers fixes that, and keeping the name as a tiebreak
    /// preserves the old ordering for names that carry no version at all.
    ///
    /// The names also carry an architecture (`…-macos-aarch64`), which this
    /// deliberately does not yet consider: a universal binary running its
    /// x86_64 slice should prefer the x86_64 download, but there is no Intel
    /// build to be wrong for until the deployment-target decision lands.
    private static func grokDownloadRank(_ name: String) -> [Int] {
        // Anchored to the digits immediately after the "grok-" prefix. An
        // unanchored digit run matches the "64" in "…-macos-aarch64", which
        // would rank an unversioned download above every real one.
        let afterPrefix = name.hasPrefix("grok-") ? String(name.dropFirst("grok-".count)) : name
        guard let range = afterPrefix.range(of: #"\A\d+(?:\.\d+)*"#, options: .regularExpression) else {
            return []
        }
        return afterPrefix[range].split(separator: ".").compactMap { Int($0) }
    }

    /// Whether `lhs` is a newer version than `rhs`.
    ///
    /// `[Int]` is not `Comparable` in Swift, so the element-wise walk has to be
    /// written out. Differing component counts fall through to the length
    /// check, which makes "1.2.3" newer than "1.2" and puts a name carrying no
    /// version at all below every versioned one.
    private static func isNewerVersion(_ lhs: [Int], than rhs: [Int]) -> Bool {
        for (lhsPart, rhsPart) in zip(lhs, rhs) where lhsPart != rhsPart {
            return lhsPart > rhsPart
        }
        return lhs.count > rhs.count
    }

    private static func detectedHomeDirectory() -> URL? {
        if let pw = getpwuid(getuid())?.pointee,
           let homeCString = pw.pw_dir {
            return URL(fileURLWithPath: String(cString: homeCString), isDirectory: true)
        }
        return URL(fileURLWithPath: NSHomeDirectory(), isDirectory: true)
    }
}





#endif







