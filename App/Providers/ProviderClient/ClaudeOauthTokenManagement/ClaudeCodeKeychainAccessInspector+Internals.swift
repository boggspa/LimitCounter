import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - ClaudeCodeKeychainAccessInspector

/// Reads a keychain item's access list without touching its secret, so the
/// decision to read it can be taken without risking a prompt.
///
/// Attribute and reference queries, and the access-list calls, never need
/// the decrypt authorization, so none of this can put up a dialog — which is
/// the whole point. The pure evaluator is `access(decryptEntries:…)`, kept
/// free of Security types so it can be tested anywhere.
nonisolated extension ClaudeCodeKeychainAccessInspector {

    /// One entry of an item's decrypt ACL, as the evaluator sees it.
    struct DecryptEntry: Equatable, Sendable {
        /// Trusted application paths; `nil` means the entry trusts every
        /// application (`security add-generic-password -A`).
        let applicationPaths: [String]?
        /// The entry's `SecKeychainPromptSelector`. Anything but 0 can demand
        /// the keychain password regardless of who asks.
        let promptSelector: UInt16

        init(applicationPaths: [String]?, promptSelector: UInt16 = 0) {
            self.applicationPaths = applicationPaths
            self.promptSelector = promptSelector
        }
    }
    #if os(macOS)
    static func accessList(of item: SecKeychainItem) -> ClaudeCodeKeychainItemAccess {
        guard let copyAccess = SecurityFrameworkSymbols.function(
                  "SecKeychainItemCopyAccess", as: CopyAccessFunction.self),
              let copyMatchingACLs = SecurityFrameworkSymbols.function(
                  "SecAccessCopyMatchingACLList", as: CopyMatchingACLListFunction.self),
              let copyContents = SecurityFrameworkSymbols.function(
                  "SecACLCopyContents", as: ACLCopyContentsFunction.self),
              let copyApplicationData = SecurityFrameworkSymbols.function(
                  "SecTrustedApplicationCopyData", as: TrustedApplicationCopyDataFunction.self) else {
            return .unknown
        }

        var accessReference: Unmanaged<SecAccess>?
        guard copyAccess(item, &accessReference) == errSecSuccess,
              let accessObject = accessReference?.takeRetainedValue() else {
            return .unknown
        }

        var incomplete = false
        var entries: [DecryptEntry] = []
        if let decryptACLs = copyMatchingACLs(accessObject, kSecACLAuthorizationDecrypt)?.takeRetainedValue() as? [SecACL] {
            for acl in decryptACLs {
                var applications: Unmanaged<CFArray>?
                var description: Unmanaged<CFString>?
                var selector = SecKeychainPromptSelector()
                guard copyContents(acl, &applications, &description, &selector) == errSecSuccess else {
                    incomplete = true
                    continue
                }
                _ = description?.takeRetainedValue()
                guard let applicationList = applications?.takeRetainedValue() else {
                    entries.append(DecryptEntry(applicationPaths: nil, promptSelector: selector.rawValue))
                    continue
                }
                guard let trustedApplications = applicationList as? [SecTrustedApplication] else {
                    incomplete = true
                    continue
                }
                var paths: [String] = []
                for application in trustedApplications {
                    var dataReference: Unmanaged<CFData>?
                    guard copyApplicationData(application, &dataReference) == errSecSuccess,
                          let data = dataReference?.takeRetainedValue() as Data?,
                          let path = String(data: data, encoding: .utf8) else {
                        incomplete = true
                        continue
                    }
                    paths.append(path.trimmingCharacters(in: CharacterSet(charactersIn: "\0")))
                }
                entries.append(DecryptEntry(applicationPaths: paths, promptSelector: selector.rawValue))
            }
        } else {
            incomplete = true
        }

        var partitionList: String?
        if let partitionAuthorization = SecurityFrameworkSymbols.constant("kSecACLAuthorizationPartitionID"),
           let partitionACLs = copyMatchingACLs(accessObject, partitionAuthorization as CFString)?.takeRetainedValue() as? [SecACL],
           let partitionACL = partitionACLs.first {
            var applications: Unmanaged<CFArray>?
            var description: Unmanaged<CFString>?
            var selector = SecKeychainPromptSelector()
            if copyContents(partitionACL, &applications, &description, &selector) == errSecSuccess {
                _ = applications?.takeRetainedValue()
                if let text = description?.takeRetainedValue() {
                    partitionList = text as String
                }
            }
        }

        return Self.access(
            decryptEntries: entries,
            partitionList: partitionList,
            inspectionIncomplete: incomplete,
            thisAppPaths: thisAppPaths,
            thisAppTeamIdentifier: thisAppTeamIdentifier
        )
    }
    /// The spellings macOS may have stored for this app in an access list:
    /// the bundle for an app, the executable for anything else.
    static let thisAppPaths: [String] = {
        var paths: [String] = []
        for url in [Bundle.main.bundleURL, Bundle.main.executableURL].compactMap({ $0 }) {
            for spelling in [url.standardizedFileURL.resolvingSymlinksInPath().path, url.path] where !paths.contains(spelling) {
                paths.append(spelling)
            }
        }
        return paths
    }()
    #endif
}
