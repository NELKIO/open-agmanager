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
        try syncLocalFiles(account: account, homeDirectory: homeDirectory, commit: { _ in })
    }

    private static func syncLocalFiles(
        account: ManagedAccount,
        homeDirectory: URL,
        commit: (String) throws -> Void
    ) throws {
        let geminiDir = homeDirectory.appendingPathComponent(".gemini")
        let cliDir = geminiDir.appendingPathComponent("antigravity-cli")
        let payloadStr = try buildKeyringJSONPayload(token: account.token)
        let cliFile = cliDir.appendingPathComponent("antigravity-oauth-token").path

        // ~/.gemini/oauth_creds.json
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

        // ~/.gemini/google_accounts.json
        let accountsFile = geminiDir.appendingPathComponent("google_accounts.json").path

        // Snapshot all destinations before touching any. Publish the PTY-watched file last.
        let originals: [(Data, mode_t)?] = try [accountsFile, oauthFile, cliFile].map { path in
            var info = stat()
            if lstat(path, &info) != 0 {
                if errno == ENOENT { return nil }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw POSIXError(.EINVAL) }
            return (try Data(contentsOf: URL(fileURLWithPath: path)), info.st_mode & 0o777)
        }
        var accounts: [String: Any] = [:]
        if let (bytes, _) = originals[0] {
            guard let object = try JSONSerialization.jsonObject(with: bytes) as? [String: Any],
                  object["old"] == nil || object["old"] is [String],
                  object["active"] == nil || object["active"] is String || object["active"] is NSNull else {
                throw CLICredentialError.invalidPayload("Cannot preserve google_accounts.json")
            }
            accounts = object
        }
        var history = accounts["old"] as? [String] ?? []
        if let prior = accounts["active"] as? String { history.append(prior) }
        var seen: Set<String> = [account.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()]
        accounts["old"] = history.filter {
            let key = $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            return !key.isEmpty && seen.insert(key).inserted
        }
        accounts["active"] = account.email
        let accountsData = try JSONSerialization.data(withJSONObject: accounts, options: [.prettyPrinted, .sortedKeys])
        let updates = [(accountsFile, accountsData), (oauthFile, oauthData), (cliFile, Data(payloadStr.utf8))]
        var written = 0
        do {
            for (path, data) in updates {
                try SystemOps.atomicReplace(path: path, data: data, mode: 0o600)
                written += 1
            }
            try commit(payloadStr)
        } catch {
            var rollbackFailed = false
            for index in (0..<written).reversed() {
                let (path, replacement) = updates[index]
                do {
                    // Do not undo an intervening write by a running CLI.
                    guard try Data(contentsOf: URL(fileURLWithPath: path)) == replacement else {
                        throw POSIXError(.EBUSY)
                    }
                    if let (data, mode) = originals[index] {
                        try SystemOps.atomicReplace(path: path, data: data, mode: mode)
                    } else if unlink(path) != 0 {
                        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    }
                } catch { rollbackFailed = true }
            }
            if rollbackFailed {
                throw CLICredentialError.securityFailed("Local credential rollback incomplete: \(error.localizedDescription)")
            }
            throw error
        }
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
        // `security -i` parses commands, not opaque data. Only emit a single canonical
        // go-keyring argument; keep the CLI's default ACL (no -A) and secrets off argv.
        guard encodedValue.hasPrefix(goKeyringPrefix) else { return "" }
        let payload = String(encodedValue.dropFirst(goKeyringPrefix.count))
        guard let data = Data(base64Encoded: payload), !data.isEmpty,
              data.base64EncodedString() == payload else { return "" }
        return "add-generic-password -U -s \(keychainService) -a \(keychainAccount) -w \(encodedValue)\n"
    }

    public enum KeychainReadResult: Sendable {
        case found(CLICredentialSnapshot)
        case notFound
        case readFailed
    }

    public static func readCurrentCLICredentialsResult(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> KeychainReadResult {
        if homeDirectory.standardizedFileURL.path != FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path {
            if let snap = readLocalFileCredentials(homeDirectory: homeDirectory) {
                return .found(snap)
            }
            return .notFound
        }
        do {
            return try withKeychainLock {
                do {
                    guard let raw = try readKeychainValue() else {
                        if let local = readLocalFileCredentials(homeDirectory: homeDirectory) {
                            return .found(local)
                        }
                        return .notFound
                    }
                    let snap = try parseCredentialPayload(decodeGoKeyringValue(raw))
                    return .found(snap)
                } catch CLICredentialError.securityFailed {
                    if let local = readLocalFileCredentials(homeDirectory: homeDirectory) {
                        return .found(local)
                    }
                    return .readFailed
                } catch {
                    return .readFailed
                }
            }
        } catch {
            return .readFailed
        }
    }

    public static func readCurrentCLICredentials(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> CLICredentialSnapshot? {
        if case .found(let snap) = readCurrentCLICredentialsResult(homeDirectory: homeDirectory) {
            return snap
        }
        return nil
    }

    /// Caller already holds `withKeychainLock` (e.g. pool recovery followed by account lookup).
    public static func readCurrentCLICredentialsLocked(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> CLICredentialSnapshot? {
        do {
            guard let raw = try readKeychainValue() else {
                return readLocalFileCredentials(homeDirectory: homeDirectory)
            }
            return try parseCredentialPayload(decodeGoKeyringValue(raw))
        } catch CLICredentialError.securityFailed {
            return readLocalFileCredentials(homeDirectory: homeDirectory)
        } catch {
            return nil
        }
    }

    // `/usr/bin/security` returns errSecItemNotFound (-25300) in the low byte of its exit status.
    private static let itemNotFound: Int32 = 44

    private static func readKeychainValue() throws -> String? {
        let res = SystemOps.runProcess("/usr/bin/security", arguments: [
            "find-generic-password", "-s", keychainService, "-a", keychainAccount, "-w"
        ], timeout: 5)
        if res.exitCode == itemNotFound { return nil }
        guard res.exitCode == 0, !res.stdout.isEmpty else {
            throw CLICredentialError.securityFailed("Could not read CLI credential (exit \(res.exitCode))")
        }
        // Remove only the newline printed by `security`, never trim malformed input into a valid secret.
        let raw = res.stdout.hasSuffix("\n") ? String(res.stdout.dropLast()) : res.stdout
        guard !raw.isEmpty else { throw CLICredentialError.invalidPayload("Empty CLI credential") }
        return raw
    }

    /// Best-effort read for display only. For mutations use `snapshotKeychainSecret` under the lock.
    public static func readRawKeychainSecret() -> String? {
        try? readKeychainValue()
    }

    /// Returns nil only for a missing item. Canonicalizes valid plain-JSON/non-canonical base64 credentials
    /// so rollback via `security -i` stays safe without wedging switches.
    public static func snapshotKeychainSecret() throws -> String? {
        try restorableSecret(readKeychainValue())
    }

    static func restorableSecret(_ value: String?) throws -> String? {
        guard let raw = value else { return nil }
        if (try? validatedUpdateCommand(for: raw)) != nil {
            return raw
        }
        if let decoded = try? decodeGoKeyringValue(raw),
           (try? parseCredentialPayload(decoded)) != nil {
            let canonical = encodeGoKeyringValue(decoded)
            _ = try validatedUpdateCommand(for: canonical)
            return canonical
        }
        throw CLICredentialError.invalidPayload("Expected a go-keyring CLI credential")
    }

    public static func restoreKeychainSecret(_ secret: String?) throws {
        if let secret {
            try writeKeychainOnly(encodedValue: secret)
            return
        }
        let res = SystemOps.runProcess("/usr/bin/security", arguments: [
            "delete-generic-password", "-s", keychainService, "-a", keychainAccount
        ])
        guard res.exitCode == 0 || res.exitCode == itemNotFound, try readKeychainValue() == nil else {
            throw CLICredentialError.securityFailed("Could not restore the absence of the CLI credential")
        }
    }

    private static func validatedUpdateCommand(for encodedValue: String) throws -> String {
        let cmd = buildSecurityUpdateCommand(encodedValue: encodedValue)
        guard !cmd.isEmpty, let decoded = try? decodeGoKeyringValue(encodedValue),
              (try? parseCredentialPayload(decoded)) != nil else {
            throw CLICredentialError.invalidPayload("Expected a go-keyring CLI credential")
        }
        return cmd
    }

    /// Updates ONLY the macOS Keychain item (`service="gemini"`, `account="antigravity"`) without touching
    /// `~/.gemini/antigravity-cli/antigravity-oauth-token` (so open `agy-pty` sessions are never disrupted).
    public static func writeKeychainOnly(encodedValue: String) throws {
        let cmd = try validatedUpdateCommand(for: encodedValue)
        let res = SystemOps.runProcess("/usr/bin/security", arguments: ["-i"], stdin: Data(cmd.utf8), timeout: 15)
        // Interactive mode can exit successfully after a command failed. Do not retry by deleting
        // the original item and never include interactive output (potentially the secret) in errors.
        guard res.exitCode == 0, try readKeychainValue() == encodedValue else {
            throw CLICredentialError.securityFailed("Could not verify CLI credential update (exit \(res.exitCode))")
        }
    }

    /// Encodes `token` and updates ONLY the macOS Keychain item (prompt-free, zero local file side effects).
    public static func writeKeychainOnly(token: OAuthTokenData) throws {
        let payload = try buildKeyringJSONPayload(token: token)
        let encoded = encodeGoKeyringValue(payload)
        try writeKeychainOnly(encodedValue: encoded)
    }

    /// Explicit switches only. Temporary pool handshakes must not advance this generation.
    public struct GlobalOwner: Codable, Equatable, Sendable {
        public let generation: UInt64
        public let email: String?
        public let refreshToken: String
        public let updatedAt: Int64
    }

    public struct GlobalSnapshot: Equatable, Sendable {
        public let credential: CLICredentialSnapshot?
        public let keychainPresent: Bool
        public let owner: GlobalOwner?
        public let tokenFile: CLICredentialSnapshot?
        public var generation: UInt64? { owner?.generation }
    }

    private static func usesKeychain(_ home: URL) -> Bool {
        home.standardizedFileURL.path == FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
    }

    private static func ownerURL(_ home: URL) -> URL {
        let directory = usesKeychain(home) ? SystemOps.appSupportDirectory : home.appendingPathComponent(".gemini")
        return directory.appendingPathComponent("cli_global_owner.json")
    }

    private static func tokenURL(_ home: URL) -> URL {
        home.appendingPathComponent(".gemini/antigravity-cli/antigravity-oauth-token")
    }

    private static func readFile(_ url: URL) throws -> Data? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw POSIXError(.EINVAL) }
        return try Data(contentsOf: url)
    }

    private static func credential(from data: Data) throws -> CLICredentialSnapshot {
        guard let json = String(data: data, encoding: .utf8) else { throw CLICredentialError.invalidPayload("Invalid UTF-8") }
        return try parseCredentialPayload(json)
    }

    /// Caller holds `withKeychainLock`. Only a missing file means no recorded owner.
    public static func readGlobalOwnerLocked(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> GlobalOwner? {
        guard let data = try readFile(ownerURL(homeDirectory)) else { return nil }
        let owner = try JSONDecoder().decode(GlobalOwner.self, from: data)
        guard !owner.refreshToken.isEmpty else { throw CLICredentialError.invalidPayload("Missing global owner credential") }
        return owner
    }

    @discardableResult
    private static func recordGlobalOwnerLocked(email: String?, refreshToken: String, home: URL) throws -> GlobalOwner {
        let generation = try readGlobalOwnerLocked(homeDirectory: home)?.generation ?? 0
        guard generation < UInt64.max else { throw POSIXError(.EOVERFLOW) }
        let owner = GlobalOwner(generation: generation + 1, email: email,
                                refreshToken: refreshToken, updatedAt: Int64(Date().timeIntervalSince1970))
        try SystemOps.atomicReplace(path: ownerURL(home).path, data: JSONEncoder().encode(owner), mode: 0o600)
        return owner
    }

    private static func snapshotLocked(home: URL, original: String?) throws -> GlobalSnapshot {
        let file = try readFile(tokenURL(home)).map(credential(from:))
        let current = try original.map { try parseCredentialPayload(decodeGoKeyringValue($0)) }
            ?? file ?? readFile(home.appendingPathComponent(".gemini/oauth_creds.json")).map(credential(from:))
        return GlobalSnapshot(credential: current, keychainPresent: original != nil,
                              owner: try readGlobalOwnerLocked(homeDirectory: home), tokenFile: file)
    }

    public static func globalSnapshotLocked(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> GlobalSnapshot {
        try snapshotLocked(home: homeDirectory, original: usesKeychain(homeDirectory) ? snapshotKeychainSecret() : nil)
    }

    public static func globalSnapshot(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
                                      timeout: TimeInterval? = nil, isCancelled: (() -> Bool)? = { Task.isCancelled }) throws -> GlobalSnapshot {
        try withKeychainLock(timeout: timeout, isCancelled: isCancelled, homeDirectory: homeDirectory) {
            try globalSnapshotLocked(homeDirectory: homeDirectory)
        }
    }

    /// Before staging any lease, establish an owner once. Ambiguous or leased baselines fail closed.
    public static func establishBaselineOwnerLocked(leasedRefreshTokens: Set<String>,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> GlobalOwner {
        if let owner = try readGlobalOwnerLocked(homeDirectory: homeDirectory) { return owner }
        let snapshot = try globalSnapshotLocked(homeDirectory: homeDirectory)
        guard let current = snapshot.credential, !leasedRefreshTokens.contains(current.refreshToken),
              snapshot.tokenFile == nil || snapshot.tokenFile?.refreshToken == current.refreshToken else {
            throw CLICredentialError.securityFailed("Cannot verify an unleased CLI owner")
        }
        return try recordGlobalOwnerLocked(email: current.email, refreshToken: current.refreshToken, home: homeDirectory)
    }

    /// Check the watched file alone, never falling back to Keychain or oauth_creds.json.
    public static func tokenFileCredentialLocked(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> CLICredentialSnapshot? {
        try readFile(tokenURL(homeDirectory)).map(credential(from:))
    }

    /// Caller holds the credential lock. A missing file may indicate logout; never recreate it.
    @discardableResult
    public static func restoreTokenFileIfOwnedLocked(by leasedRefreshToken: String, original: Data?, expectedOwner: GlobalOwner,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) throws -> Bool {
        let url = tokenURL(homeDirectory)
        guard leasedRefreshToken != expectedOwner.refreshToken,
              try readGlobalOwnerLocked(homeDirectory: homeDirectory) == expectedOwner,
              let current = try readFile(url), try credential(from: current).refreshToken == leasedRefreshToken else { return false }
        if let original, try credential(from: original).refreshToken != expectedOwner.refreshToken { return false }
        guard try readFile(url) == current else { return false }
        if let original { try SystemOps.atomicReplace(path: url.path, data: original, mode: 0o600) }
        else { try FileManager.default.removeItem(at: url) }
        return true
    }

    public static var keychainLockFileURL: URL {
        SystemOps.appSupportDirectory.appendingPathComponent(".agy-pool-auth.lock")
    }

    /// Serializes macOS Keychain updates and transient `agy-pool` startup handshakes across all processes
    /// (`Open AGManager` GUI, `agy-pty`, and concurrent `agy-pool` invocations).
    public static func withKeychainLock<T>(_ body: () throws -> T) throws -> T {
        try withKeychainLock(timeout: nil, isCancelled: nil, body)
    }

    public static func withKeychainLock<T>(timeout: TimeInterval?, isCancelled: (() -> Bool)? = { Task.isCancelled },
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser, _ body: () throws -> T) throws -> T {
        // StoreLock appends .lock; retain the same lock inode as older clients.
        let url = usesKeychain(homeDirectory) ? keychainLockFileURL : homeDirectory.appendingPathComponent(".gemini/.agy-pool-auth.lock")
        let lock = try StoreLock(url.deletingPathExtension(), timeout: timeout, isCancelled: isCancelled)
        return try withExtendedLifetime(lock) { try body() }
    }

    public static func switchActiveCLIAccount(
        _ account: ManagedAccount,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws {
        _ = try switchIfUnchanged(account, expected: nil, homeDirectory: homeDirectory, timeout: nil, isCancelled: nil)
    }

    /// Returns false on an intervening login, logout, token change or owner-generation change.
    public static func switchActiveCLIAccount(_ account: ManagedAccount, expected: GlobalSnapshot,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        timeout: TimeInterval? = nil, isCancelled: (() -> Bool)? = { Task.isCancelled }) throws -> Bool {
        try switchIfUnchanged(account, expected: expected, homeDirectory: homeDirectory, timeout: timeout, isCancelled: isCancelled)
    }

    private static func switchIfUnchanged(_ account: ManagedAccount, expected: GlobalSnapshot?, homeDirectory: URL,
        timeout: TimeInterval?, isCancelled: (() -> Bool)?) throws -> Bool {
        try withKeychainLock(timeout: timeout, isCancelled: isCancelled, homeDirectory: homeDirectory) {
            // nil means missing only. Unrecognized or unreadable secrets throw before ANY write.
            let useKeychain = usesKeychain(homeDirectory)
            let original = useKeychain ? try snapshotKeychainSecret() : nil
            if let expected, try snapshotLocked(home: homeDirectory, original: original) != expected { return false }
            if isCancelled?() == true { throw CancellationError() }
            guard !account.token.refreshToken.isEmpty else { throw CLICredentialError.invalidPayload("Missing refresh token") }
            try syncLocalFiles(account: account, homeDirectory: homeDirectory) { payload in
                guard useKeychain else {
                    try recordGlobalOwnerLocked(email: account.email, refreshToken: account.token.refreshToken, home: homeDirectory)
                    return
                }
                let staged = encodeGoKeyringValue(payload)
                do {
                    try writeKeychainOnly(encodedValue: staged)
                    try recordGlobalOwnerLocked(email: account.email, refreshToken: account.token.refreshToken, home: homeDirectory)
                } catch {
                    do {
                        let current = try readKeychainValue()
                        if current != original {
                            // A login outside our lock must not be deleted or overwritten on rollback.
                            guard current == staged else { throw POSIXError(.EBUSY) }
                            try restoreKeychainSecret(original)
                        }
                    } catch {
                        throw CLICredentialError.securityFailed("CLI credential update and Keychain rollback failed")
                    }
                    throw error
                }
            }
            return true
        }
    }
}
