import CryptoKit
import Foundation
import Security
import LocalAuthentication
import OSLog
import SQLite3
#if os(macOS)
import Darwin
#endif


// MARK: - KimiOAuthRefreshCoordinator (extension)

extension KimiOAuthRefreshCoordinator {

    /// Takes the lock the CLI's own refresh takes for this slot:
    /// `oauth/<slot>.lock`, a directory kept fresh by `heartbeatLock`.
    func acquireRefreshLock(configRoot: URL, slot: String) async throws -> URL {
        let fileManager = FileManager.default
        let oauthDirectory = configRoot.appendingPathComponent("oauth", isDirectory: true)
        let lockTarget = oauthDirectory.appendingPathComponent(slot)
        let lockURL = oauthDirectory.appendingPathComponent("\(slot).lock", isDirectory: true)

        do {
            try fileManager.createDirectory(
                at: oauthDirectory,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            if !fileManager.fileExists(atPath: lockTarget.path) {
                guard fileManager.createFile(
                    atPath: lockTarget.path,
                    contents: Data(),
                    attributes: [.posixPermissions: 0o600]
                ) else {
                    throw CocoaError(.fileWriteUnknown)
                }
            }
        } catch {
            throw ProviderFetchError.credentialExpired(
                "Limit Counter needs read/write access to `~/.kimi-code` to renew Kimi's rotating OAuth token. Import the folder again in Kimi settings."
            )
        }

        let deadline = Date().addingTimeInterval(Self.lockWaitTimeout)
        while true {
            do {
                try fileManager.createDirectory(
                    at: lockURL,
                    withIntermediateDirectories: false,
                    attributes: [.posixPermissions: 0o700]
                )
                return lockURL
            } catch {
                guard fileManager.fileExists(atPath: lockURL.path) else {
                    throw ProviderFetchError.networkError(underlying: error)
                }

                if let modifiedAt = try? lockURL.resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate,
                   Date().timeIntervalSince(modifiedAt) > 10 {
                    try? fileManager.removeItem(at: lockURL)
                    continue
                }

                guard Date() < deadline else {
                    if fileManager.fileExists(atPath: lockURL.path) {
                        throw ProviderFetchError.networkError(
                            underlying: CocoaError(.fileLocking)
                        )
                    }
                    continue
                }
                try? await Task.sleep(nanoseconds: 250_000_000)
            }
        }
    }
    func heartbeatLock(at lockURL: URL) -> Task<Void, Never> {
        Task {
            while !Task.isCancelled {
                try? FileManager.default.setAttributes(
                    [.modificationDate: Date()],
                    ofItemAtPath: lockURL.path
                )
                try? await Task.sleep(nanoseconds: 1_000_000_000)
            }
        }
    }
    func verifyCredentialDirectoryIsWritable(fileURL: URL) throws {
        let probeURL = fileURL.deletingLastPathComponent()
            .appendingPathComponent(".limit-counter-write-probe-\(UUID().uuidString)")
        do {
            try Data().write(to: probeURL, options: .withoutOverwriting)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: probeURL.path
            )
            try FileManager.default.removeItem(at: probeURL)
        } catch {
            try? FileManager.default.removeItem(at: probeURL)
            throw ProviderFetchError.credentialExpired(
                "Limit Counter needs read/write access to `~/.kimi-code` to renew Kimi's rotating OAuth token. Import the folder again in Kimi settings."
            )
        }
    }
    func addDeviceHeaders(to request: inout URLRequest, configRoot: URL) {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String
            ?? "1.0"
        let deviceIDURL = configRoot.appendingPathComponent("device_id")
        let deviceID = (try? String(contentsOf: deviceIDURL, encoding: .utf8))?
            .trimmingCharacters(in: .whitespacesAndNewlines)

        request.setValue("kimi_code_cli", forHTTPHeaderField: "X-Msh-Platform")
        request.setValue(asciiHeader(version), forHTTPHeaderField: "X-Msh-Version")
        request.setValue(asciiHeader(ProcessInfo.processInfo.hostName), forHTTPHeaderField: "X-Msh-Device-Name")
        #if os(macOS)
        let platformName = "macOS"
        #else
        let platformName = "iOS"
        #endif
        request.setValue(asciiHeader("\(platformName) \(ProcessInfo.processInfo.operatingSystemVersionString)"), forHTTPHeaderField: "X-Msh-Device-Model")
        request.setValue(asciiHeader(ProcessInfo.processInfo.operatingSystemVersionString), forHTTPHeaderField: "X-Msh-Os-Version")
        if let deviceID, !deviceID.isEmpty {
            request.setValue(asciiHeader(deviceID), forHTTPHeaderField: "X-Msh-Device-Id")
        }
    }
    func asciiHeader(_ value: String) -> String {
        let scalars = value.unicodeScalars.filter { $0.value >= 0x20 && $0.value <= 0x7e }
        let sanitized = String(String.UnicodeScalarView(scalars))
            .trimmingCharacters(in: .whitespacesAndNewlines)
        return sanitized.isEmpty ? "unknown" : sanitized
    }
}
