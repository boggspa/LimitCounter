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











}

