import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - CursorProviderClient (local state)

extension CursorProviderClient {
    #if os(macOS)

    func openCursorSnapshotDatabase(at url: URL) -> OpaquePointer? {
        for candidate in cursorDatabaseCandidates(for: url) {
            guard FileManager.default.isReadableFile(atPath: candidate.path) else { continue }

            var db: OpaquePointer?
            let uri = candidate.absoluteString + "?mode=ro&immutable=1"
            if sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI, nil) == SQLITE_OK,
               let db {
                return db
            }

            if let db {
        sqlite3_close(db)
    }

}

        return nil
    }
    func cursorDatabaseCandidates(for url: URL) -> [URL] {
        let stateDBURL = cursorStateDBURL(for: url)

        if stateDBURL.lastPathComponent == "state.vscdb.backup" {
            return [
                stateDBURL,
                stateDBURL.deletingLastPathComponent().appendingPathComponent("state.vscdb")
            ]
        }

        guard stateDBURL.lastPathComponent == "state.vscdb" else {
            return [stateDBURL]
        }

        return [
            stateDBURL,
            stateDBURL.deletingLastPathComponent().appendingPathComponent("state.vscdb.backup")
        ]
    }
    func resolvedStateDBURL(customPath: String?) -> URL {
        if let customPath, !customPath.isEmpty {
            return cursorStateDBURL(for: URL(fileURLWithPath: customPath))
        }

        let homePath = NSHomeDirectory()
        let realHomePath: String
        if let containerRange = homePath.range(of: "/Library/Containers/") {
            realHomePath = String(homePath[..<containerRange.lowerBound])
        } else {
            realHomePath = homePath
        }
        let realHome = URL(fileURLWithPath: realHomePath)

        return realHome.appendingPathComponent("Library/Application Support/Cursor/User/globalStorage/state.vscdb")
    }
    func cursorStateDBURL(for url: URL) -> URL {
        if url.lastPathComponent == "state.vscdb" || url.lastPathComponent == "state.vscdb.backup" {
            return url
        }

        if isDirectory(url) || url.hasDirectoryPath || url.pathExtension.isEmpty {
            return url.appendingPathComponent("state.vscdb")
        }

        return url
    }
    func resolveSecurityScopedURL(from bookmarkData: Data) throws -> URL {
        var isStale = false
        let resolvedURL = try URL(
            resolvingBookmarkData: bookmarkData,
            options: .withSecurityScope,
            bookmarkDataIsStale: &isStale
        )
        print("[CursorProvider] Bookmark is stale: \(isStale)")
        return resolvedURL
    }
    func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return false
        }
        return isDirectory.boolValue
    }
    #endif
}
