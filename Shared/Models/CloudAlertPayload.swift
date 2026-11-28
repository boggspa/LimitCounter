import Foundation
import CryptoKit




public extension CloudAlertPayload {
    /// Carry account identity through the existing CloudKit signature field.
    /// Keeping the original components first lets older clients continue to
    /// classify alerts without adding fields to the deployed record schema.
    /// Labels are presentation only: renaming an account must not create a
    /// second alert or reset-history entry for the same event.
    nonisolated static func cloudSignature(
        _ signature: String,
        account: ProviderAccountKey,
        label _: String?
    ) -> String {
        guard !account.isPrimary else { return signature }
        let metadata = ["accountKey": account.rawValue]
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.sortedKeys]
        guard let data = try? encoder.encode(metadata) else { return signature }
        return baseCloudSignature(signature) + "|account-v1:" + data.base64EncodedString()
    }

    /// Read the account suffix, or recover the slot from a reset signature
    /// written by the first account-aware builds. Invalid metadata never
    /// redirects an alert to another provider or an invented account slot.
    nonisolated static func cloudAccount(
        from signature: String,
        providerID: ProviderID
    ) -> (slot: String, label: String?) {
        let primary: (slot: String, label: String?) = (ProviderAccountKey.primarySlot, nil)
        if let suffix = signature.range(of: "|account-v1:", options: .backwards) {
            guard let data = Data(base64Encoded: String(signature[suffix.upperBound...])),
                  let metadata = try? JSONDecoder().decode([String: String].self, from: data),
                  let rawKey = metadata["accountKey"],
                  let account = ProviderAccountKey(rawValue: rawKey),
                  account.providerID == providerID,
                  !account.isPrimary else {
                return primary
            }
            return (account.slot, metadata["label"])
        }

        let parts = signature.split(separator: "|", omittingEmptySubsequences: false)
        guard parts.count >= 4, parts[0] == "reset",
              let account = ProviderAccountKey(rawValue: String(parts[1])),
              account.providerID == providerID else {
            return primary
        }
        return (account.slot, nil)
    }

    nonisolated static func baseCloudSignature(_ signature: String) -> String {
        guard let suffix = signature.range(of: "|account-v1:", options: .backwards) else {
            return signature
        }
        return String(signature[..<suffix.lowerBound])
    }

    /// Derive `kind` and `windowLabel` from the signature string produced by
    /// `CloudKitSyncService.alertDescriptor(for:)`.
    ///
    /// Signature shapes:
    /// - `"reset|<provider>|<kind>|<detectedAt>|<label>|<resetKind>"` (the
    ///   trailing reset kind is optional; older builds omit it)
    /// - `"signal|scheduledReset|<label>"`
    /// - `"signal|unexpectedRecovery|<label>"`
    /// - `"error"`
    /// - `"exhausted|<label>"`
    /// - `"critical|<label>"`
    /// - `"warning|<label>"`
    nonisolated static func parse(
        signature: String
    ) -> (kind: CloudAlertKind, windowLabel: String?, resetKind: QuotaResetKind?) {
        let parts = baseCloudSignature(signature).split(separator: "|", omittingEmptySubsequences: false).map(String.init)
        guard let first = parts.first else { return (.threshold, nil, nil) }
        switch first {
        case "reset":
            guard parts.count >= 4 else { return (.threshold, nil, nil) }
            let label = parts.count >= 5 ? parts[4] : nil
            let resetKind = parts.count >= 6 ? QuotaResetKind(rawValue: parts[5]) : nil
            switch parts[2] {
            case "scheduledReset": return (.scheduledReset, label, resetKind ?? .scheduled)
            case "unexpectedRecovery": return (.unexpectedRecovery, label, resetKind)
            case "resetAvailable": return (.resetAvailable, label, resetKind ?? .bankedAvailable)
            default: return (.threshold, label, resetKind)
            }
        case "signal":
            guard parts.count >= 2 else { return (.threshold, nil, nil) }
            let label = parts.count >= 3 ? String(parts[2]) : nil
            switch parts[1] {
            case "scheduledReset": return (.scheduledReset, label, .scheduled)
            case "unexpectedRecovery": return (.unexpectedRecovery, label, nil)
            default: return (.threshold, label, nil)
            }
        case "error":
            return (.error, nil, nil)
        case "exhausted", "critical", "warning":
            let label = parts.count >= 2 ? String(parts[1]) : nil
            return (.threshold, label, nil)
        default:
            return (.threshold, nil, nil)
        }
    }
}

