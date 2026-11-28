import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - CredentialImportService (extension)

extension CredentialImportService {
    static func detectedHomeDirectory() -> URL? {
        #if os(macOS)
        let homePath = NSHomeDirectory()
        let realHomePath: String
        if let containerRange = homePath.range(of: "/Library/Containers/") {
            realHomePath = String(homePath[..<containerRange.lowerBound])
        } else {
            realHomePath = homePath
        }
        return URL(fileURLWithPath: realHomePath)
        #else
        nil
        #endif
    }
    static func makeSecurityScopedBookmarkData(for url: URL) -> Data? {
        #if os(macOS)
        do {
            let didStartAccessing = url.startAccessingSecurityScopedResource()
            defer {
                if didStartAccessing {
                    url.stopAccessingSecurityScopedResource()
                }
            }

            return try url.bookmarkData(options: [.withSecurityScope, .securityScopeAllowOnlyReadAccess])
        } catch {
            print("[CredentialImportService] Failed to create bookmark: \(error)")
            return nil
        }
        #else
        return nil
        #endif
    }
    static func makeSecurityScopedReadWriteBookmarkData(for url: URL) -> Data? {
        #if os(macOS)
        do {
            let didStartAccessing = url.startAccessingSecurityScopedResource()
            defer {
                if didStartAccessing {
                    url.stopAccessingSecurityScopedResource()
                }
            }

            return try url.bookmarkData(options: [.withSecurityScope])
        } catch {
            print("[CredentialImportService] Failed to create read-write bookmark: \(error)")
            return nil
        }
        #else
        return nil
        #endif
    }
    static func grokRootURL(fromSelectedURL url: URL) -> URL {
        let resourceValues = try? url.resourceValues(forKeys: [.isDirectoryKey])
        let isDirectory = resourceValues?.isDirectory ?? url.hasDirectoryPath

        if isDirectory {
            if url.lastPathComponent == "bin" || url.lastPathComponent == "downloads" {
                return url.deletingLastPathComponent()
            }
            return url
        }

        let parent = url.deletingLastPathComponent()
        if parent.lastPathComponent == "bin" || parent.lastPathComponent == "downloads" {
            return parent.deletingLastPathComponent()
        }
        return parent
    }
    static func grokRootContainsExecutable(_ rootURL: URL) -> Bool {
        let fileManager = FileManager.default
        let binURL = rootURL.appendingPathComponent("bin/grok")
        if fileManager.fileExists(atPath: binURL.path) || fileManager.isExecutableFile(atPath: binURL.path) {
            return true
        }

        let downloadsURL = rootURL.appendingPathComponent("downloads")
        guard let candidates = try? fileManager.contentsOfDirectory(
            at: downloadsURL,
            includingPropertiesForKeys: nil,
            options: [.skipsHiddenFiles]
        ) else {
            return false
        }

        return candidates.contains { candidate in
            candidate.lastPathComponent.hasPrefix("grok-")
                && fileManager.isExecutableFile(atPath: candidate.path)
        }
    }
    static func antigravityRootURL(fromSelectedURL url: URL) -> URL {
        if url.lastPathComponent == "antigravity-oauth-token" {
            return url.deletingLastPathComponent()
        }
        if url.lastPathComponent == ".gemini" {
            return url.appendingPathComponent("antigravity-cli", isDirectory: true)
        }
        return url
    }
}
