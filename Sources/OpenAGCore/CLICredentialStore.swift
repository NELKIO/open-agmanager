import Darwin
import Foundation

public enum CLICredentialError: LocalizedError, Sendable {
    case securityFailed(String)
    case invalidPayload(String)

    public var errorDescription: String? {
        switch self {
        case .securityFailed(let msg): return "Keychain error: \(msg)"
        case .invalidPayload(let msg): return "Invalid credential payload: \(msg)"
        }
    }
}

public struct CLICredentialSnapshot: Equatable, Sendable {
    public let refreshToken: String
    public let accessToken: String?
    public let email: String?

    public init(refreshToken: String, accessToken: String? = nil, email: String? = nil) {
        self.refreshToken = refreshToken
        self.accessToken = accessToken
        self.email = email
    }
}

/// Manages macOS Keychain (`gemini` / `antigravity`, `go-keyring-base64:` format)
/// and local `~/.gemini` credential files used by `agy` CLI.
public enum CLICredentialStore {
    public static let keychainService = "gemini"
    public static let keychainAccount = "antigravity"
    public static let goKeyringPrefix = "go-keyring-base64:"
    public static let oauthScope =
        "https://www.googleapis.com/auth/userinfo.email openid https://www.googleapis.com/auth/cloud-platform https://www.googleapis.com/auth/userinfo.profile"

    // MARK: - Payload Encoding / Decoding (pure, testable)

    public static func formatExpiryISO8601(unixSeconds: Int64) -> String {
        let secs = unixSeconds > 10_000_000_000 ? unixSeconds / 1000 : unixSeconds
        let date = Date(timeIntervalSince1970: TimeInterval(secs > 0 ? secs : Int64(Date().timeIntervalSince1970)))
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        let raw = formatter.string(from: date)
        // Convert .123Z -> .123000Z to match Go time.RFC3339Nano / AntigravityManager format
        if let dot = raw.lastIndex(of: "."), raw.hasSuffix("Z") {
            let frac = raw[raw.index(after: dot)..<raw.index(before: raw.endIndex)]
            if frac.count == 3 {
                return "\(raw[..<raw.index(before: raw.endIndex)])000Z"
            }
        }
        return raw
    }

    public static func buildKeyringJSONPayload(token: OAuthTokenData) throws -> String {
        var root: [String: Any] = [
            "token": [
                "access_token": token.accessToken,
                "token_type": token.tokenType.isEmpty ? "Bearer" : token.tokenType,
                "refresh_token": token.refreshToken,
                "expiry": formatExpiryISO8601(unixSeconds: token.expiryTimestamp)
            ],
            "auth_method": "consumer"
        ]
        if let idToken = token.idToken, !idToken.isEmpty {
            root["id_token"] = idToken
        }
        let data = try JSONSerialization.data(withJSONObject: root, options: [.sortedKeys])
        guard let str = String(data: data, encoding: .utf8) else {
            throw CLICredentialError.invalidPayload("UTF-8 encoding failed")
        }
        return str
    }

    public static func encodeGoKeyringValue(_ jsonPayload: String) -> String {
        let b64 = Data(jsonPayload.utf8).base64EncodedString()
        return goKeyringPrefix + b64
    }

    public static func decodeGoKeyringValue(_ raw: String) throws -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.hasPrefix(goKeyringPrefix) {
            let b64 = String(trimmed.dropFirst(goKeyringPrefix.count))
            guard let data = Data(base64Encoded: b64),
                  let decoded = String(data: data, encoding: .utf8) else {
                throw CLICredentialError.invalidPayload("Invalid go-keyring-base64 payload")
            }
            return decoded
        }
        return trimmed
    }

    public static func parseCredentialPayload(_ jsonString: String) throws -> CLICredentialSnapshot {
        guard let data = jsonString.data(using: .utf8),
              let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CLICredentialError.invalidPayload("JSON is not an object")
        }
        let email = obj["id_token_email"] as? String ?? obj["email"] as? String
        if let nested = obj["token"] as? [String: Any],
           let rt = nested["refresh_token"] as? String, !rt.isEmpty {
            return CLICredentialSnapshot(
                refreshToken: rt,
                accessToken: nested["access_token"] as? String,
                email: email
            )
        }
        if let rt = obj["refresh_token"] as? String, !rt.isEmpty {
            return CLICredentialSnapshot(
                refreshToken: rt,
                accessToken: obj["access_token"] as? String,
                email: email
            )
        }
        throw CLICredentialError.invalidPayload("refresh_token missing")
    }

    // MARK: - Local File Sync (testable with custom homeDirectory)

    public static func syncLocalFiles(
        account: ManagedAccount,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws {
        let geminiDir = homeDirectory.appendingPathComponent(".gemini")
        let cliDir = geminiDir.appendingPathComponent("antigravity-cli")
        let fm = FileManager.default
        try fm.createDirectory(at: cliDir, withIntermediateDirectories: true)

        // 1. ~/.gemini/antigravity-cli/antigravity-oauth-token
        let payloadStr = try buildKeyringJSONPayload(token: account.token)
        let cliFile = cliDir.appendingPathComponent("antigravity-oauth-token").path
        try SystemOps.atomicReplace(path: cliFile, data: Data(payloadStr.utf8), mode: 0o600)

        // 2. ~/.gemini/oauth_creds.json
        let expiryMs: Int64 = account.token.expiryTimestamp > 10_000_000_000
            ? account.token.expiryTimestamp
            : account.token.expiryTimestamp * 1000
        var oauthDict: [String: Any] = [
            "access_token": account.token.accessToken,
            "refresh_token": account.token.refreshToken,
            "token_type": account.token.tokenType.isEmpty ? "Bearer" : account.token.tokenType,
            "expiry_date": expiryMs,
            "scope": oauthScope
        ]
        if let idToken = account.token.idToken, !idToken.isEmpty {
            oauthDict["id_token"] = idToken
        }
        let oauthData = try JSONSerialization.data(withJSONObject: oauthDict, options: [.prettyPrinted, .sortedKeys])
        let oauthFile = geminiDir.appendingPathComponent("oauth_creds.json").path
        try SystemOps.atomicReplace(path: oauthFile, data: oauthData, mode: 0o600)

        // 3. ~/.gemini/google_accounts.json
        let accountsDict: [String: Any] = [
            "active": account.email,
            "old": []
        ]
        let accountsData = try JSONSerialization.data(withJSONObject: accountsDict, options: [.prettyPrinted, .sortedKeys])
        let accountsFile = geminiDir.appendingPathComponent("google_accounts.json").path
        try SystemOps.atomicReplace(path: accountsFile, data: accountsData, mode: 0o600)
    }

    public static func readLocalFileCredentials(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> CLICredentialSnapshot? {
        let geminiDir = homeDirectory.appendingPathComponent(".gemini")
        let candidates = [
            geminiDir.appendingPathComponent("antigravity-cli/antigravity-oauth-token"),
            geminiDir.appendingPathComponent("oauth_creds.json")
        ]
        for url in candidates {
            if let text = try? String(contentsOf: url, encoding: .utf8),
               let snap = try? parseCredentialPayload(text) {
                return snap
            }
        }
        return nil
    }

    // MARK: - macOS Keychain Operations (matches agy / go-keyring `/usr/bin/security` ACL — zero prompts, never passes secrets in argv)

    public static func buildSecurityUpdateCommand(encodedValue: String) -> String {
        // Match `agy` CLI (`go-keyring`)'s exact command WITHOUT `-A`:
        // passing `-A` calls `SecKeychainItemSetAccess` and triggers a mandatory macOS Keychain
        // password dialog on every single switch. Because `agy` itself reads the item via
        // `/usr/bin/security find-generic-password`, keeping the item under `/usr/bin/security`'s
        // default Apple-signed ACL avoids all prompts for both switching and `agy` CLI reads.
        return "add-generic-password -U -s \(keychainService) -a \(keychainAccount) -w \(encodedValue)\n"
    }

    public static func readCurrentCLICredentials(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> CLICredentialSnapshot? {
        // Check local ~/.gemini credential files first to avoid spawning any process on startup.
        if let local = readLocalFileCredentials(homeDirectory: homeDirectory) {
            return local
        }
        // Fallback: read via `/usr/bin/security` (same Apple-signed binary `agy` / `go-keyring` uses),
        // passing only non-secret service/account identifiers so no ACL mismatch prompt is triggered.
        let res = SystemOps.runProcess("/usr/bin/security", arguments: [
            "find-generic-password",
            "-s", keychainService,
            "-a", keychainAccount,
            "-w"
        ], timeout: 4)
        if res.exitCode == 0 {
            let secret = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            if !secret.isEmpty,
               let decoded = try? decodeGoKeyringValue(secret),
               let snap = try? parseCredentialPayload(decoded) {
                return snap
            }
        }
        return nil
    }

    /// Reads the raw `go-keyring-base64:...` secret currently stored in macOS Keychain for `agy`.
    public static func readRawKeychainSecret() -> String? {
        let res = SystemOps.runProcess("/usr/bin/security", arguments: [
            "find-generic-password",
            "-s", keychainService,
            "-a", keychainAccount,
            "-w"
        ], timeout: 5)
        guard res.exitCode == 0 else { return nil }
        let secret = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        return secret.isEmpty ? nil : secret
    }

    /// Updates ONLY the macOS Keychain item (`service="gemini"`, `account="antigravity"`) without touching
    /// `~/.gemini/antigravity-cli/antigravity-oauth-token` (so open `agy-pty` sessions are never disrupted).
    public static func writeKeychainOnly(encodedValue: String) throws {
        let cmd = buildSecurityUpdateCommand(encodedValue: encodedValue)
        var res = SystemOps.runProcess("/usr/bin/security", arguments: ["-i"], stdin: Data(cmd.utf8), timeout: 15)
        if res.exitCode != 0 {
            let recreateCmd =
                "delete-generic-password -s \(keychainService) -a \(keychainAccount)\n"
                + "add-generic-password -s \(keychainService) -a \(keychainAccount) -w \(encodedValue)\n"
            res = SystemOps.runProcess("/usr/bin/security", arguments: ["-i"], stdin: Data(recreateCmd.utf8), timeout: 15)
        }
        if res.exitCode != 0 {
            let errText = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw CLICredentialError.securityFailed(errText.isEmpty ? "security -i exited with \(res.exitCode)" : errText)
        }
    }

    /// Encodes `token` and updates ONLY the macOS Keychain item (prompt-free, zero local file side effects).
    public static func writeKeychainOnly(token: OAuthTokenData) throws {
        let payload = try buildKeyringJSONPayload(token: token)
        let encoded = encodeGoKeyringValue(payload)
        try writeKeychainOnly(encodedValue: encoded)
    }

    public static var keychainLockFileURL: URL {
        SystemOps.appSupportDirectory.appendingPathComponent(".agy-pool-auth.lock")
    }

    /// Serializes macOS Keychain updates and transient `agy-pool` startup handshakes across all processes
    /// (`Open AGManager` GUI, `agy-pty`, and concurrent `agy-pool` invocations).
    public static func withKeychainLock<T>(_ body: () throws -> T) rethrows -> T {
        let dir = SystemOps.appSupportDirectory
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let fd = open(keychainLockFileURL.path, O_CREAT | O_RDWR, 0o600)
        if fd >= 0 {
            _ = flock(fd, LOCK_EX)
        }
        defer {
            if fd >= 0 {
                _ = flock(fd, LOCK_UN)
                close(fd)
            }
        }
        return try body()
    }

    public static func switchActiveCLIAccount(
        _ account: ManagedAccount,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws {
        try withKeychainLock {
            try writeKeychainOnly(token: account.token)
            try syncLocalFiles(account: account, homeDirectory: homeDirectory)
        }
    }
}
