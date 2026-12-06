import Foundation
import Security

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

    // MARK: - macOS Keychain Operations (native Security.framework — never passes secrets in argv)

    public static func readCurrentCLICredentials(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> CLICredentialSnapshot? {
        // Check local ~/.gemini credential files first to avoid triggering a macOS Keychain prompt on startup.
        if let local = readLocalFileCredentials(homeDirectory: homeDirectory) {
            return local
        }
        let query: [String: Any] = [
            kSecClass as String: kSecClassGenericPassword,
            kSecAttrService as String: keychainService,
            kSecAttrAccount as String: keychainAccount,
            kSecReturnData as String: true,
            kSecMatchLimit as String: kSecMatchLimitOne
        ]
        var result: AnyObject?
        let status = SecItemCopyMatching(query as CFDictionary, &result)
        if status == errSecSuccess,
           let data = result as? Data,
           let secret = String(data: data, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !secret.isEmpty,
           let decoded = try? decodeGoKeyringValue(secret),
           let snap = try? parseCredentialPayload(decoded) {
            return snap
        }
        return nil
    }

    public static func switchActiveCLIAccount(
        _ account: ManagedAccount,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws {
        let payload = try buildKeyringJSONPayload(token: account.token)
        let encoded = encodeGoKeyringValue(payload)

        // Use `/usr/bin/security -i` via stdin so the secret never appears in process argv,
        // `-U` updates atomically without deleting an existing working credential first,
        // and `-A` allows ad-hoc patched `agy` CLI to read the Keychain item without prompts.
        let cmd = "add-generic-password -U -a \(keychainAccount) -s \(keychainService) -w \(encoded) -A\n"
        let res = SystemOps.runProcess("/usr/bin/security", arguments: ["-i"], stdin: Data(cmd.utf8), timeout: 15)
        if res.exitCode != 0 {
            let errText = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw CLICredentialError.securityFailed(errText.isEmpty ? "security -i exited with \(res.exitCode)" : errText)
        }

        try syncLocalFiles(account: account, homeDirectory: homeDirectory)
    }
}
