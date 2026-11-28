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
nonisolated enum ClaudeCodeKeychainAccessInspector {
    static let securityToolPath = "/usr/bin/security"
    static let securityToolPartition = "apple-tool:"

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

    static func access(
        decryptEntries: [DecryptEntry],
        partitionList: String?,
        inspectionIncomplete: Bool,
        thisAppPaths: [String],
        thisAppTeamIdentifier: String?
    ) -> ClaudeCodeKeychainItemAccess {
        guard !decryptEntries.isEmpty else { return .unknown }

        var securityTool = ClaudeCodeKeychainItemAccess.Verdict.untrusted
        var thisApp = ClaudeCodeKeychainItemAccess.Verdict.untrusted
        for entry in decryptEntries where entry.promptSelector == 0 {
            guard let paths = entry.applicationPaths else {
                securityTool = .trusted
                thisApp = .trusted
                break
            }
            if paths.contains(securityToolPath) {
                securityTool = .trusted
            }
            if paths.contains(where: { thisAppPaths.contains($0) }) {
                thisApp = .trusted
            }
        }

        // Being trusted is not enough: the partition list must name the
        // caller's partition too, or macOS asks for the password anyway.
        if securityTool == .trusted,
           partitionListAllows(partitionList, securityToolPartition) == false {
            securityTool = .untrusted
        }
        if thisApp == .trusted,
           let thisAppTeamIdentifier,
           partitionListAllows(partitionList, "teamid:\(thisAppTeamIdentifier)") == false {
            thisApp = .untrusted
        }

        // A rejection drawn from an incomplete reading is not a rejection.
        if inspectionIncomplete {
            if securityTool == .untrusted { securityTool = .unknown }
            if thisApp == .untrusted { thisApp = .unknown }
        }
        return ClaudeCodeKeychainItemAccess(securityTool: securityTool, thisApp: thisApp)
    }

    /// Whether a partition list names a partition. `nil` when the text is not
    /// recognisably a partition list (older items have none at all), in which
    /// case it must not be allowed to veto anything.
    static func partitionListAllows(_ partitionList: String?, _ partition: String) -> Bool? {
        guard let partitionList = partitionList.map(decodedPartitionList),
              looksLikePartitionList(partitionList) else { return nil }
        return partitionList.contains(partition)
    }

    /// The partition ACL's description as macOS hands it over: the hex
    /// encoding of a property list such as
    /// `<dict><key>Partitions</key><array><string>apple-tool:</string>…`,
    /// which is also what `security dump-keychain -a` prints. Verified on
    /// macOS 26 against Claude Code's item. Anything that is not wholly hex is
    /// returned as it came, so a future plain-text rendering still works.
    static func decodedPartitionList(_ text: String) -> String {
        guard text.count >= 2, text.allSatisfy(\.isHexDigit),
              let data = ClaudeCodeSecurityToolReader.hexDecoded(text),
              let decoded = String(data: data, encoding: .utf8) else {
            return text
        }
        return decoded
    }

    static func looksLikePartitionList(_ text: String) -> Bool {
        ["apple:", "apple-tool:", "teamid:", "cdhash:", "Partitions"].contains { text.contains($0) }
    }

    #if os(macOS)
    static func inspect(service: String, account: String) -> ClaudeCodeKeychainItemInspection {
        var query: [String: Any] = [
            kSecClass as String:            kSecClassGenericPassword,
            kSecAttrService as String:      service,
            kSecAttrAccount as String:      account,
            kSecMatchLimit as String:       kSecMatchLimitOne,
            kSecReturnAttributes as String: true,
            kSecReturnRef as String:        true
        ]
        ClaudeCodeKeychainNoUIQuery.apply(to: &query)

        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        switch status {
        case errSecSuccess:
            break
        case errSecItemNotFound:
            return .notFound
        default:
            return .failed(status)
        }
        guard let attributes = result as? [String: Any],
              let reference = attributes[kSecValueRef as String] else {
            return .found(.unknown)
        }
        let item = unsafeDowncast(reference as AnyObject, to: SecKeychainItem.self)
        return .found(accessList(of: item))
    }

    private typealias CopyAccessFunction = @convention(c) (
        SecKeychainItem,
        UnsafeMutablePointer<Unmanaged<SecAccess>?>
    ) -> OSStatus
    private typealias CopyMatchingACLListFunction = @convention(c) (
        SecAccess,
        CFTypeRef
    ) -> Unmanaged<CFArray>?
    private typealias ACLCopyContentsFunction = @convention(c) (
        SecACL,
        UnsafeMutablePointer<Unmanaged<CFArray>?>,
        UnsafeMutablePointer<Unmanaged<CFString>?>,
        UnsafeMutablePointer<SecKeychainPromptSelector>
    ) -> OSStatus
    private typealias TrustedApplicationCopyDataFunction = @convention(c) (
        SecTrustedApplication,
        UnsafeMutablePointer<Unmanaged<CFData>?>
    ) -> OSStatus

    private static func accessList(of item: SecKeychainItem) -> ClaudeCodeKeychainItemAccess {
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
    private static let thisAppPaths: [String] = {
        var paths: [String] = []
        for url in [Bundle.main.bundleURL, Bundle.main.executableURL].compactMap({ $0 }) {
            for spelling in [url.standardizedFileURL.resolvingSymlinksInPath().path, url.path] where !paths.contains(spelling) {
                paths.append(spelling)
            }
        }
        return paths
    }()

    /// The Team ID this build is signed with — the partition macOS files an
    /// "Always Allow" for this app under.
    private static let thisAppTeamIdentifier: String? = {
        var code: SecCode?
        guard SecCodeCopySelf([], &code) == errSecSuccess, let code else { return nil }
        var staticCode: SecStaticCode?
        guard SecCodeCopyStaticCode(code, [], &staticCode) == errSecSuccess, let staticCode else { return nil }
        var information: CFDictionary?
        guard SecCodeCopySigningInformation(
                  staticCode,
                  SecCSFlags(rawValue: UInt32(kSecCSSigningInformation)),
                  &information
              ) == errSecSuccess,
              let dictionary = information as? [String: Any] else {
            return nil
        }
        return dictionary[kSecCodeInfoTeamIdentifier as String] as? String
    }()
    #else
    static func inspect(service: String, account: String) -> ClaudeCodeKeychainItemInspection {
        .found(.unknown)
    }
    #endif
}

