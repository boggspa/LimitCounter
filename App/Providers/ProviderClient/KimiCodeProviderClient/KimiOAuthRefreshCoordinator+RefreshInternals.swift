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
    func shouldRefresh(_ oauthFile: KimiOAuthFile, now: Date = Date()) -> Bool {
        let dynamicLeeway = max(
            Self.minimumRefreshLeeway,
            (oauthFile.expiresIn ?? 0) * 0.5
        )
        return oauthFile.expiresAt - now.timeIntervalSince1970 < dynamicLeeway
    }
    func loadOAuthFile(at url: URL) throws -> KimiOAuthFile {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile {
            throw ProviderFetchError.credentialExpired(
                "Kimi Code CLI has no sign-in at `credentials/\(url.lastPathComponent)`. Run `/login` in Kimi Code, then import `~/.kimi-code` again in Kimi settings."
            )
        } catch {
            throw ProviderFetchError.networkError(underlying: error)
        }

        do {
            return try JSONDecoder().decode(KimiOAuthFile.self, from: data)
        } catch {
            throw ProviderFetchError.parsingError("Unable to read Kimi CLI OAuth file.")
        }
    }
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
    func refresh(
        refreshToken: String,
        environment: KimiCodeEnvironment,
        configRoot: URL,
        session: URLSession
    ) async throws -> KimiOAuthRefreshResponse {
        // A sign-in only renews with the deployment that issued it.
        guard let tokenURL = environment.tokenURL else {
            throw ProviderFetchError.parsingError("Kimi Code's OAuth host is not a valid URL.")
        }
        var request = URLRequest(url: tokenURL)
        request.httpMethod = "POST"
        request.cachePolicy = .reloadIgnoringLocalAndRemoteCacheData
        request.timeoutInterval = 30
        request.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        addDeviceHeaders(to: &request, configRoot: configRoot)

        var components = URLComponents()
        components.queryItems = [
            URLQueryItem(name: "client_id", value: Self.clientID),
            URLQueryItem(name: "grant_type", value: "refresh_token"),
            URLQueryItem(name: "refresh_token", value: refreshToken)
        ]
        request.httpBody = components.percentEncodedQuery?.data(using: .utf8)

        let data: Data
        let response: URLResponse
        do {
            (data, response) = try await session.data(for: request)
        } catch {
            throw ProviderFetchError.networkError(underlying: error)
        }

        guard let httpResponse = response as? HTTPURLResponse else {
            throw ProviderFetchError.unknown
        }

        let oauthErrorCode = ((try? JSONSerialization.jsonObject(with: data)) as? [String: Any])?["error"] as? String
        KimiLog.info(
            "Kimi Code OAuth renewal \(tokenURL.host ?? "?"): HTTP \(httpResponse.statusCode)"
            + (oauthErrorCode.map { ", error \($0)" } ?? "")
        )
        if httpResponse.statusCode == 401
            || httpResponse.statusCode == 403
            || oauthErrorCode == "invalid_grant" {
            throw KimiOAuthRefreshFailure.rejected
        }

        switch httpResponse.statusCode {
        case 200..<300:
            do {
                let refreshed = try JSONDecoder().decode(KimiOAuthRefreshResponse.self, from: data)
                guard !refreshed.accessToken.isEmpty,
                      !refreshed.refreshToken.isEmpty,
                      refreshed.expiresIn > 0 else {
                    throw ProviderFetchError.parsingError("Kimi OAuth refresh returned incomplete credentials.")
                }
                return refreshed
            } catch let error as ProviderFetchError {
                throw error
            } catch {
                throw ProviderFetchError.parsingError("Unable to parse Kimi OAuth refresh response.")
            }
        case 429:
            throw ProviderFetchError.rateLimited
        default:
            throw ProviderFetchError.parsingError(
                "Kimi OAuth refresh returned HTTP \(httpResponse.statusCode)."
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
    func persist(
        _ refreshed: KimiOAuthRefreshResponse,
        preserving previous: KimiOAuthFile,
        at fileURL: URL,
        now: Date = Date()
    ) throws {
        let data: Data
        do {
            let currentData = try Data(contentsOf: fileURL)
            guard var json = try JSONSerialization.jsonObject(with: currentData) as? [String: Any] else {
                throw CocoaError(.fileReadCorruptFile)
            }
            json["access_token"] = refreshed.accessToken
            json["refresh_token"] = refreshed.refreshToken
            json["expires_at"] = floor(now.timeIntervalSince1970 + refreshed.expiresIn)
            json["expires_in"] = refreshed.expiresIn
            json["scope"] = refreshed.scope ?? previous.scope ?? "kimi-code"
            json["token_type"] = refreshed.tokenType ?? previous.tokenType ?? "Bearer"
            data = try JSONSerialization.data(
                withJSONObject: json,
                options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
            )
        } catch {
            throw ProviderFetchError.parsingError("Unable to update Kimi CLI OAuth credentials.")
        }

        do {
            try data.write(to: fileURL, options: .atomic)
            try FileManager.default.setAttributes(
                [.posixPermissions: 0o600],
                ofItemAtPath: fileURL.path
            )
        } catch {
            throw ProviderFetchError.credentialExpired(
                "Limit Counter needs read/write access to `~/.kimi-code` to save Kimi's rotated OAuth token. Import the folder again in Kimi settings."
            )
        }
    }
}
