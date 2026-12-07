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

extension DevinLocalStateReader {

    static func resolvedDatabaseURL(bookmarkURL: URL, customPath: URL?) -> URL {
        if isDirectory(bookmarkURL), let customPath {
            return customPath
        }
        return bookmarkURL
    }
    static func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: url.path, isDirectory: &isDirectory) else {
            return false
        }
        return isDirectory.boolValue
    }
    static func loadAllCachedPlanInfos(from url: URL) throws -> [DevinStateSnapshot] {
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
        let reactRows = try decodeAllKeyedRows(db: db, query: reactQuery)
        if !reactRows.isEmpty {
            print("[DevinLocalStateReader] Found \(reactRows.count) reactSettings user account(s)")
            // Load shared local metadata once
            let localMetadata = try loadLocalMetadata(from: db)
            let signedIn = reactRows.count > 1 ? loadSignedInAccount(from: db) : nil
            return reactRows.map { row in
                DevinStateSnapshot(
                    planInfo: row.planInfo,
                    localMetadata: localMetadata,
                    cachedAt: cachedAt,
                    isSignedIn: signedIn?.matches(rowKey: row.key, planInfo: row.planInfo)
                )
            }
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
        let snapshots = try decodeAllRows(db: db, query: legacyQuery)
        if !snapshots.isEmpty {
            let localMetadata = try loadLocalMetadata(from: db)
            return snapshots.map { DevinStateSnapshot(planInfo: $0, localMetadata: localMetadata, cachedAt: cachedAt) }
        }

        print("[DevinLocalStateReader] No plan info rows found")
        return []
    }
    /// The account the Devin app is signed in to, as two independent clues:
    /// the `user-<id>` its auth status names, and the address of its last
    /// sign-in. Used only to compare against each cached row in memory; none
    /// of it is logged, labelled or stored.
    struct SignedInAccount {
        let authStatusUserStatus: Data?
        let lastLoginEmail: String?

        /// True or false when either clue is available, nil when neither is.
        func matches(rowKey: String, planInfo: DevinCachedPlanInfo) -> Bool? {
            var decided = false
            if let authStatusUserStatus,
               let range = rowKey.range(of: "user-", options: .backwards) {
                let userToken = String(rowKey[range.lowerBound...])
                if userToken.count > "user-".count, let needle = userToken.data(using: .utf8) {
                    if authStatusUserStatus.range(of: needle) != nil { return true }
                    decided = true
                }
            }
            if let lastLoginEmail,
               let address = DevinProviderClient.identityComponent(from: planInfo.accountIdentityText) {
                if address == lastLoginEmail { return true }
                decided = true
            }
            return decided ? false : nil
        }
    }

    static func loadSignedInAccount(from db: OpaquePointer) -> SignedInAccount? {
        var userStatus: Data?
        if let text = try? loadTextValue(
            from: db,
            keys: ["devinAuthStatus", "windsurfAuthStatus", "codeiumAuthStatus"]
        ),
           let data = text.data(using: .utf8),
           let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let encoded = json["userStatusProtoBinaryBase64"] as? String {
            userStatus = Data(base64Encoded: encoded)
        }

        var lastLoginEmail: String?
        if let text = try? loadTextValue(
            from: db,
            keys: ["codeium.devin-auth", "codeium.windsurf-auth"]
        ),
           let data = text.data(using: .utf8),
           let json = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
           let email = (json["lastLoginEmail"] as? String)?
               .trimmingCharacters(in: .whitespacesAndNewlines)
               .lowercased(),
           !email.isEmpty {
            lastLoginEmail = email
        }

        guard userStatus != nil || lastLoginEmail != nil else { return nil }
        return SignedInAccount(authStatusUserStatus: userStatus, lastLoginEmail: lastLoginEmail)
    }

    static func decodeAllKeyedRows(
        db: OpaquePointer,
        query: String
    ) throws -> [(key: String, planInfo: DevinCachedPlanInfo)] {
        let keyedQuery = query.replacingOccurrences(of: "SELECT value FROM", with: "SELECT key, value FROM")
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, keyedQuery, -1, &statement, nil) == SQLITE_OK, let statement else {
            print("[DevinLocalStateReader] Failed to prepare keyed statement")
            return []
        }
        defer { sqlite3_finalize(statement) }

        var results: [(key: String, planInfo: DevinCachedPlanInfo)] = []
        while sqlite3_step(statement) == SQLITE_ROW {
            guard let keyPointer = sqlite3_column_text(statement, 0),
                  let valuePointer = sqlite3_column_text(statement, 1) else {
                continue
            }
            let key = String(cString: keyPointer)
            let jsonString = String(cString: valuePointer)
            print("[DevinLocalStateReader] Got JSON row (\(jsonString.utf8.count) bytes)")
            guard let data = jsonString.data(using: .utf8) else { continue }
            do {
                let planInfo = try JSONDecoder().decode(DevinCachedPlanInfo.self, from: data)
                print("[DevinLocalStateReader] Successfully decoded plan: \(planInfo.planName) (account identity \(planInfo.accountIdentityText == nil ? "absent" : "present"))")
                results.append((key: key, planInfo: planInfo))
            } catch {
                print("[DevinLocalStateReader] JSON decode error for row: \(error)")
            }
        }
        return results
    }

    static func decodeAllRows(db: OpaquePointer, query: String) throws -> [DevinCachedPlanInfo] {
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
    static func loadLocalMetadata(from db: OpaquePointer) throws -> DevinLocalMetadata {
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
    static func loadJSONObject(from db: OpaquePointer, keys: [String]) throws -> [String: Any]? {
        guard let text = try loadTextValue(from: db, keys: keys),
              let data = text.data(using: .utf8),
              let object = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return nil
        }
        return object
    }
    static func loadJSONDictionary(from db: OpaquePointer, keys: [String]) throws -> [String: [String: Any]]? {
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
    static func loadTextValue(from db: OpaquePointer, key: String) throws -> String? {
        return try loadTextValue(from: db, keys: [key])
    }

    static func loadTextValue(from db: OpaquePointer, keys: [String]) throws -> String? {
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
    static func loadDate(from db: OpaquePointer, key: String) throws -> Date? {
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
    static func resolveSecurityScopedURL(from bookmarkData: Data) throws -> URL {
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
