import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - DevinLocalStateReader

enum DevinLocalStateReader {
    static func loadCachedPlanInfo(customPath: URL? = nil, bookmarkData: Data? = nil) throws -> [DevinStateSnapshot] {
        print("[DevinLocalStateReader] Searching for state.vscdb...")

        // If we have bookmark data, resolve it first (this gives us sandbox access)
        if let bookmarkData = bookmarkData {
            print("[DevinLocalStateReader] Resolving security-scoped bookmark...")
            do {
                let resolvedURL = try resolveSecurityScopedURL(from: bookmarkData)
                print("[DevinLocalStateReader] Resolved bookmark to: \(resolvedURL.path)")

                // Start accessing the security-scoped resource
                let accessGranted = resolvedURL.startAccessingSecurityScopedResource()
                defer {
                    if accessGranted {
                        resolvedURL.stopAccessingSecurityScopedResource()
                        print("[DevinLocalStateReader] Stopped accessing security-scoped resource")
                    }
                }

                if accessGranted {
                    print("[DevinLocalStateReader] Security-scoped access granted")
                    let bookmarkLoadURL = resolvedDatabaseURL(
                        bookmarkURL: resolvedURL,
                        customPath: customPath
                    )
                    let states = try loadAllCachedPlanInfos(from: bookmarkLoadURL)
                    if !states.isEmpty {
                        print("[DevinLocalStateReader] Successfully loaded \(states.count) account(s) from bookmark")
                        return states
                    }
                } else {
                    print("[DevinLocalStateReader] Failed to get security-scoped access")
                }
            } catch {
                print("[DevinLocalStateReader] Failed to resolve bookmark: \(error)")
            }
        }

        // If user provided a custom path, try that next
        if let customPath = customPath {
            print("[DevinLocalStateReader] Trying user-provided path: \(customPath.path)")
            print("[DevinLocalStateReader] Exists: \(FileManager.default.fileExists(atPath: customPath.path))")
            print("[DevinLocalStateReader] Readable: \(FileManager.default.isReadableFile(atPath: customPath.path))")

            let states = try loadAllCachedPlanInfos(from: customPath)
            if !states.isEmpty {
                print("[DevinLocalStateReader] Successfully loaded \(states.count) account(s) from user-provided path")
                return states
            }
            print("[DevinLocalStateReader] Failed to load from user-provided path")
        }

        // There used to be an auto-discovery fallback here that reconstructed
        // the real home directory by stripping "/Library/Containers/" out of
        // NSHomeDirectory() and then opened Devin's state.vscdb directly.
        //
        // It could never work: the app is sandboxed, so the open failed every
        // time and the reader fell through to notConfigured anyway. What it did
        // leave behind was worse than useless — the reconstructed paths and the
        // "Library/Application Support/Devin/User/globalStorage/state.vscdb"
        // literals were compiled into the shipped binary, where anyone running
        // `strings` over it would find an app that says it only reads other
        // apps' state through a user-granted picker apparently probing for one
        // unconditionally. Dead code is not free when it contradicts the privacy
        // promise. Reading Devin's state now requires the bookmark or an
        // explicit path, both of which the user grants.
        print("[DevinLocalStateReader] No granted Devin state database; not configured")
        throw ProviderFetchError.notConfigured
    }

    private static func resolvedDatabaseURL(bookmarkURL: URL, customPath: URL?) -> URL {
        if isDirectory(bookmarkURL), let customPath {
            return customPath
        }
        return bookmarkURL
    }

    private static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return false
        }
        return isDirectory.boolValue
    }

    private static func loadAllCachedPlanInfos(from url: URL) throws -> [DevinStateSnapshot] {
        guard FileManager.default.isReadableFile(atPath: url.path) else {
            print("[DevinLocalStateReader] File not readable: \(url.path)")
            return []
        }

        let cachedAt = (try? FileManager.default.attributesOfItem(atPath: url.path))?[.modificationDate] as? Date

        var db: OpaquePointer?
        let result = sqlite3_open_v2(url.path, &db, SQLITE_OPEN_READONLY, nil)
        guard result == SQLITE_OK, let db else {
            print("[DevinLocalStateReader] Failed to open DB: \(result)")
            if let db { sqlite3_close(db) }
            return []
        }
        defer { sqlite3_close(db) }

        // First try to get all per-user reactSettings entries (new Devin format)
        let reactQuery = """
        SELECT value FROM ItemTable
        WHERE key LIKE '%reactSettings.cachedPlanInfoData:user-%'
        ORDER BY LENGTH(value) DESC;
        """
        var snapshots = try decodeAllRows(db: db, query: reactQuery)
        if !snapshots.isEmpty {
            print("[DevinLocalStateReader] Found \(snapshots.count) reactSettings user account(s)")
            // Load shared local metadata once
            let localMetadata = try loadLocalMetadata(from: db)
            return snapshots.map { DevinStateSnapshot(planInfo: $0, localMetadata: localMetadata, cachedAt: cachedAt) }
        }

        // Fallback: try legacy keys
        let legacyQuery = """
        SELECT value FROM ItemTable 
        WHERE key IN ('devin.settings.cachedPlanInfo', 'windsurf.settings.cachedPlanInfo', 'codeium.settings.cachedPlanInfo', 'cachedPlanInfo')
        OR key LIKE '%PlanInfo%' 
        ORDER BY CASE 
            WHEN key LIKE 'devin.%' THEN 1 
            WHEN key LIKE 'windsurf.%' THEN 2 
            WHEN key LIKE 'codeium.%' THEN 3 
            ELSE 4 
        END
        LIMIT 1;
        """
        snapshots = try decodeAllRows(db: db, query: legacyQuery)
        if !snapshots.isEmpty {
            let localMetadata = try loadLocalMetadata(from: db)
            return snapshots.map { DevinStateSnapshot(planInfo: $0, localMetadata: localMetadata, cachedAt: cachedAt) }
        }

        print("[DevinLocalStateReader] No plan info rows found")
        return []
    }

    private static func decodeAllRows(db: OpaquePointer, query: String) throws -> [DevinCachedPlanInfo] {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK, let statement else {
            print("[DevinLocalStateReader] Failed to prepare statement")
            return []
        }
        defer { sqlite3_finalize(statement) }

        var results: [DevinCachedPlanInfo] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let textPointer = sqlite3_column_text(statement, 0) else {
                print("[DevinLocalStateReader] No text in column, skipping row")
                continue
            }
            let jsonString = String(cString: textPointer)
            // The row carries the account's email and display name, so only
            // its size is logged, never its contents.
            print("[DevinLocalStateReader] Got JSON row (\(jsonString.utf8.count) bytes)")

            guard let data = jsonString.data(using: .utf8) else {
                print("[DevinLocalStateReader] Failed to convert to data, skipping row")
                continue
            }
            do {
                let planInfo = try JSONDecoder().decode(DevinCachedPlanInfo.self, from: data)
                print("[DevinLocalStateReader] Successfully decoded plan: \(planInfo.planName) (account identity \(planInfo.accountIdentityText == nil ? "absent" : "present"))")
                results.append(planInfo)
            } catch {
                print("[DevinLocalStateReader] JSON decode error for row: \(error)")
            }
        }
        return results
    }

    private static func loadLocalMetadata(from db: OpaquePointer) throws -> DevinLocalMetadata {
        let spaceMetadata = try loadJSONDictionary(from: db, keys: ["devinSpace.metadata", "windsurfSpace.metadata"])
        let resourceToSpace = try loadJSONObject(from: db, keys: ["devinSpace.resourceToSpace", "windsurfSpace.resourceToSpace"])
        let lastSessionDate = try loadDate(from: db, key: "telemetry.lastSessionDate")

        let latestSpaceAccessDate = spaceMetadata?.values
            .compactMap { $0["lastAccessed"] as? Double }
            .map { Date(timeIntervalSince1970: $0 / 1000) }
            .max()

        return DevinLocalMetadata(
            spaceCount: spaceMetadata?.count,
            resourceLinkCount: resourceToSpace?.count,
            latestSpaceAccessDate: latestSpaceAccessDate,
            lastSessionDate: lastSessionDate
        )
    }

    private static func loadJSONObject(from db: OpaquePointer, keys: [String]) throws -> [String: Any]? {
        guard let text = try loadTextValue(from: db, keys: keys),
              let data = text.data(using: .utf8),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object
    }

    private static func loadJSONDictionary(from db: OpaquePointer, keys: [String]) throws -> [String: [String: Any]]? {
        guard let object = try loadJSONObject(from: db, keys: keys) else {
            return nil
        }

        var result: [String: [String: Any]] = [:]
        for (key, value) in object {
            if let nested = value as? [String: Any] {
                result[key] = nested
            }
        }
        return result
    }

    private static func loadTextValue(from db: OpaquePointer, key: String) throws -> String? {
        return try loadTextValue(from: db, keys: [key])
    }

    private static func loadTextValue(from db: OpaquePointer, keys: [String]) throws -> String? {
        let placeholders = keys.map { _ in "?" }.joined(separator: ", ")
        let caseClauses = keys.enumerated().map { "WHEN key = ? THEN \($0.offset)" }.joined(separator: " ")
        let query = "SELECT value FROM ItemTable WHERE key IN (\(placeholders)) ORDER BY CASE \(caseClauses) ELSE \(keys.count) END LIMIT 1;"
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, query, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw ProviderFetchError.parsingError("Failed to prepare Devin metadata query.")
        }
        defer { sqlite3_finalize(statement) }

        let transientDestructor = unsafeBitCast(-1, to: sqlite3_destructor_type.self)
        var bindIndex: Int32 = 1
        
        // Bind for the IN clause
        for key in keys {
            _ = key.withCString { cString in
                sqlite3_bind_text(statement, bindIndex, cString, -1, transientDestructor)
            }
            bindIndex += 1
        }
        
        // Bind for the ORDER BY CASE clause
        for key in keys {
            _ = key.withCString { cString in
                sqlite3_bind_text(statement, bindIndex, cString, -1, transientDestructor)
            }
            bindIndex += 1
        }

        guard sqlite3_step(statement) == SQLITE_ROW else {
            return nil
        }

        guard let textPointer = sqlite3_column_text(statement, 0) else {
            return nil
        }

        return String(cString: textPointer)
    }

    private static func loadDate(from db: OpaquePointer, key: String) throws -> Date? {
        guard let text = try loadTextValue(from: db, key: key)?.trimmingCharacters(in: .whitespacesAndNewlines),
              !text.isEmpty else {
            return nil
        }

        let formatter = DateFormatter()
        formatter.locale = Locale(identifier: "en_US_POSIX")
        formatter.timeZone = TimeZone(secondsFromGMT: 0)
        formatter.dateFormat = "EEE, dd MMM yyyy HH:mm:ss zzz"
        return formatter.date(from: text)
    }

    private static func resolveSecurityScopedURL(from bookmarkData: Data) throws -> URL {
        #if os(macOS)
        var isStale = false
        return try URL(
            resolvingBookmarkData: bookmarkData,
            options: .withSecurityScope,
            bookmarkDataIsStale: &isStale
        )
        #else
        throw ProviderFetchError.notConfigured
        #endif
    }
}

