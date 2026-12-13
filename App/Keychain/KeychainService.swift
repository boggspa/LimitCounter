import Foundation
import Security

/// Stores and retrieves ProviderCredential values securely in the Keychain.
/// Main app only — widget reads only from App Group UserDefaults (no secrets).
public final class KeychainService {

    public static let shared = KeychainService()
    private let serviceName = "com.chrisizatt.LLMUsageCounter"
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()
    private var revisions: [ProviderAccountKey: UInt64] = [:]

    private init() {}

    // MARK: - Public API

    /// The primary account's credential. Every provider-keyed call is the
    /// account-keyed one for that provider's primary account, so the keychain
    /// item name (`kSecAttrAccount`) a pre-account install wrote is unchanged.
    public func credential(for providerID: ProviderID) -> ProviderCredential? {
        credential(for: .primary(providerID))
    }

    public func credential(for account: ProviderAccountKey) -> ProviderCredential? {
        guard case .value(let credential) = lookup(account, interactive: true) else { return nil }
        return credential
    }

    /// Persists a credential and reports whether Keychain accepted the write.
    /// Callers that rotate browser sessions can use the result to avoid
    /// treating an in-memory token as durable when the OS rejected it.
    @discardableResult
    public func save(_ credential: ProviderCredential, for providerID: ProviderID) -> Bool {
        save(credential, for: .primary(providerID))
    }

    @discardableResult
    public func save(_ credential: ProviderCredential, for account: ProviderAccountKey) -> Bool {
        do {
            let data = try encoder.encode(credential)
            guard write(data: data, account: account.rawValue) else { return false }
            revisions[account, default: 0] &+= 1
            return true
        } catch {
            print("[KeychainService] Failed to encode credential for \(account.rawValue): \(error.localizedDescription)")
            return false
        }
    }

    /// Atomically merges credential metadata and persists the complete
    /// credential. Rotating browser sessions use this to avoid rebuilding a
    /// credential from a stale copy and clobbering unrelated fields.
    @discardableResult
    public func updateExtraFields(
        _ updates: [String: String],
        for providerID: ProviderID
    ) -> Bool {
        updateExtraFields(updates, for: .primary(providerID))
    }

    @discardableResult
    public func updateExtraFields(
        _ updates: [String: String],
        for account: ProviderAccountKey
    ) -> Bool {
        guard let credential = credential(for: account) else {
            print("[KeychainService] Cannot update \(account.rawValue): stored credential is unavailable")
            return false
        }

        var extraFields = credential.extraFields ?? [:]
        for (key, value) in updates {
            extraFields[key] = value
        }
        let updated = ProviderCredential(
            accessToken: credential.accessToken,
            accountIdentifier: credential.accountIdentifier,
            customEndpoint: credential.customEndpoint,
            extraFields: extraFields,
            bookmarkData: credential.bookmarkData
        )
        return save(updated, for: account)
    }

    public func delete(for providerID: ProviderID) {
        delete(for: .primary(providerID))
    }

    public func delete(for account: ProviderAccountKey) {
        delete(account: account.rawValue)
        revisions[account, default: 0] &+= 1
    }

    public func hasCredential(for providerID: ProviderID) -> Bool {
        hasCredential(for: .primary(providerID))
    }

    public func hasCredential(for account: ProviderAccountKey) -> Bool {
        credential(for: account) != nil
    }

    // MARK: - Keychain Primitives

    enum Lookup {
        case value(ProviderCredential?)
        case unavailable
    }

    func readQuery(for account: ProviderAccountKey, interactive: Bool) -> [String: Any] {
        var query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: serviceName,
            kSecAttrAccount as String: account.rawValue,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        #if os(macOS)
        if !interactive { ClaudeCodeKeychainNoUIQuery.apply(to: &query) }
        #endif
        return query
    }

    func lookup(_ account: ProviderAccountKey, interactive: Bool) -> Lookup {
        let query = readQuery(for: account, interactive: interactive)
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecItemNotFound { return .value(nil) }
        guard status == errSecSuccess, let data = result as? Data,
              let credential = try? decoder.decode(ProviderCredential.self, from: data) else { return .unavailable }
        return .value(credential)
    }

    /// A sweep has two consumers, quota and history. Drop the saved result at
    /// the second read, or at the end of quota sync if one consumer skipped it.
    @MainActor
    final class RefreshReads {
        private let read: (ProviderAccountKey) -> Lookup
        private let revision: (ProviderAccountKey) -> UInt64
        private var saved: [ProviderAccountKey: (revision: UInt64, result: Lookup)] = [:]
        private var finished = false

        init(read: @escaping (ProviderAccountKey) -> Lookup, revision: @escaping (ProviderAccountKey) -> UInt64) {
            self.read = read
            self.revision = revision
        }

        func lookup(_ account: ProviderAccountKey) -> Lookup {
            guard !finished else { return read(account) }
            let current = revision(account)
            if let cached = saved.removeValue(forKey: account), cached.revision == current { return cached.result }
            let result = read(account)
            saved[account] = (current, result)
            return result
        }

        func finish() {
            finished = true
            saved.removeAll()
        }
    }

    @MainActor
    func refreshReads(userInitiated: Bool) -> RefreshReads {
        RefreshReads(read: { self.lookup($0, interactive: userInitiated) }, revision: { self.revisions[$0, default: 0] })
    }

    private func write(data: Data, account: String) -> Bool {
        let query: [CFString: Any] = [
            kSecClass:       kSecClassGenericPassword,
            kSecAttrService: serviceName,
            kSecAttrAccount: account
        ]
        let attributes: [CFString: Any] = [kSecValueData: data]

        let updateStatus = SecItemUpdate(query as CFDictionary, attributes as CFDictionary)
        if updateStatus == errSecSuccess {
            return true
        }

        if updateStatus == errSecItemNotFound {
            var newItem = query
            newItem[kSecValueData] = data
            let addStatus = SecItemAdd(newItem as CFDictionary, nil)
            guard addStatus == errSecSuccess else {
                logWriteFailure(operation: "add", account: account, status: addStatus)
                return false
            }
            return true
        }

        logWriteFailure(operation: "update", account: account, status: updateStatus)
        return false
    }

    private func logWriteFailure(operation: String, account: String, status: OSStatus) {
        let detail = SecCopyErrorMessageString(status, nil) as String? ?? "Unknown Keychain error"
        print("[KeychainService] Keychain \(operation) failed for \(account): OSStatus \(status) (\(detail))")
    }

    private func delete(account: String) {
        let query: [CFString: Any] = [
            kSecClass:       kSecClassGenericPassword,
            kSecAttrService: serviceName,
            kSecAttrAccount: account
        ]
        SecItemDelete(query as CFDictionary)
    }
}
