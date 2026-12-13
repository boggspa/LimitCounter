import CryptoKit
import Foundation
import WidgetKit
#if os(macOS)
import AppKit
#elseif canImport(UIKit)
import UIKit
#endif


// MARK: - ProviderAccountKey

/// One account of one provider.
///
/// The primary account *is* the provider: every credential, snapshot and
/// setting written before accounts existed belongs to it, and its key's
/// `rawValue` is the bare provider raw value, so nothing stored on disk had to
/// move. Additional accounts get an opaque slot and a user-chosen label kept in
/// `ProviderAccountRegistry`. Slots are identity, labels are presentation:
/// renaming "Work" to "Client" must not orphan its credential.
nonisolated public struct ProviderAccountKey: Hashable, Codable, CustomStringConvertible {
    public static let primarySlot = ""
    public static let slotSeparator: Character = "#"

    public let providerID: ProviderID
    public let slot: String

    public init(providerID: ProviderID, slot: String = ProviderAccountKey.primarySlot) {
        self.providerID = providerID
        self.slot = Self.normalizedSlot(slot)
    }

    public static func primary(_ providerID: ProviderID) -> ProviderAccountKey {
        ProviderAccountKey(providerID: providerID)
    }

    public var isPrimary: Bool { slot.isEmpty }

    /// "claude" for the primary account, "claude#k7f2q1" for a secondary one.
    /// Used wherever a provider raw value used to be a storage key, so the
    /// primary account keeps reading and writing exactly what it always did.
    public var rawValue: String {
        isPrimary ? providerID.rawValue : "\(providerID.rawValue)\(Self.slotSeparator)\(slot)"
    }

    public init?(rawValue: String) {
        let parts = rawValue.split(
            separator: Self.slotSeparator,
            maxSplits: 1,
            omittingEmptySubsequences: false
        )
        guard let first = parts.first, let providerID = ProviderID(rawValue: String(first)) else {
            return nil
        }
        let slot = parts.count > 1 ? String(parts[1]) : Self.primarySlot
        guard slot == Self.normalizedSlot(slot), parts.count == 1 || !slot.isEmpty else {
            return nil
        }
        self.init(providerID: providerID, slot: slot)
    }

    public var description: String { rawValue }

    /// Slots are short, lower-case and free of the separator so they can sit
    /// inside a keychain account name, a CloudKit record name or a defaults key.
    public static func normalizedSlot(_ slot: String) -> String {
        String(slot.lowercased().filter { $0.isASCII && ($0.isLetter || $0.isNumber) }.prefix(16))
    }

    /// A fresh slot for a new account. Six base-36 characters is plenty for a
    /// handful of accounts per provider and stays readable in a keychain list.
    public static func makeSlot() -> String {
        let alphabet = Array("abcdefghijklmnopqrstuvwxyz0123456789")
        return String((0..<6).map { _ in alphabet[Int.random(in: 0..<alphabet.count)] })
    }
}

