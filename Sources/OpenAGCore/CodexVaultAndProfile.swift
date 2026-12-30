import CryptoKit
import Foundation

// MARK: - Offline RFC 6238 TOTP (2FA) Generator

public enum TOTPGenerator {
    /// Decodes an RFC 4648 Base32 secret (case-insensitive, ignores spaces, hyphens, and `=` padding).
    public static func decodeBase32(_ raw: String) -> Data? {
        let alphabet = Array("ABCDEFGHIJKLMNOPQRSTUVWXYZ234567")
        var lookup: [Character: UInt8] = [:]
        for (i, ch) in alphabet.enumerated() {
            lookup[ch] = UInt8(i)
        }
        let cleaned = raw
            .uppercased()
            .filter { !$0.isWhitespace && $0 != "-" && $0 != "=" }
        guard !cleaned.isEmpty else { return nil }

        var buffer: UInt32 = 0
        var bitsLeft = 0
        var out: [UInt8] = []
        out.reserveCapacity((cleaned.count * 5) / 8)

        for ch in cleaned {
            guard let val = lookup[ch] else { return nil }
            buffer = (buffer << 5) | UInt32(val)
            bitsLeft += 5
            if bitsLeft >= 8 {
                bitsLeft -= 8
                out.append(UInt8((buffer >> bitsLeft) & 0xFF))
            }
        }
        return out.isEmpty ? nil : Data(out)
    }

    /// Generates an RFC 6238 SHA-1 TOTP code (6 digits, 30s period) completely offline.
    public static func generate(
        secretBase32: String,
        now: Date = Date(),
        period: Int = 30,
        digits: Int = 6
    ) -> (code: String, secondsRemaining: Int)? {
        guard let keyData = decodeBase32(secretBase32), period > 0, digits > 0, digits <= 9 else {
            return nil
        }
        let unix = Int64(now.timeIntervalSince1970)
        let counter = UInt64(max(0, unix) / Int64(period))
        var bigEndianCounter = counter.bigEndian
        let counterData = withUnsafeBytes(of: &bigEndianCounter) { Data($0) }

        let mac = HMAC<Insecure.SHA1>.authenticationCode(for: counterData, using: SymmetricKey(data: keyData))
        let bytes = Array(mac)
        let offset = Int(bytes[bytes.count - 1] & 0x0F)
        let binary: UInt32 =
            (UInt32(bytes[offset] & 0x7F) << 24)
            | (UInt32(bytes[offset + 1]) << 16)
            | (UInt32(bytes[offset + 2]) << 8)
            | UInt32(bytes[offset + 3])

        var mod: UInt32 = 1
        for _ in 0..<digits { mod *= 10 }
        let otp = binary % mod
        let code = String(format: "%0\(digits)u", otp)
        let elapsed = Int(max(0, unix) % Int64(period))
        let remaining = period - elapsed
        return (code, remaining)
    }
}

// MARK: - Local-Only Credentials Vault (NEVER exported in token JSON, stored 0600 in App Support)

public struct CodexLoginCredential: Codable, Equatable, Identifiable, Sendable {
    public var id: String { accountId.map { "account:\($0)" } ?? email.lowercased() }
    public private(set) var accountId: String?
    public var email: String
    public var password: String
    public var totpSecret: String
    public var emailCodeURL: String?
    public var notes: String?
    public var updatedAt: Int64

    public init(
        email: String,
        password: String,
        totpSecret: String = "",
        emailCodeURL: String? = nil,
        notes: String? = nil,
        updatedAt: Int64 = Int64(Date().timeIntervalSince1970),
        accountId: String? = nil
    ) {
        self.accountId = accountId
        self.email = email.trimmingCharacters(in: .whitespacesAndNewlines)
        self.password = password
        self.totpSecret = totpSecret
            .trimmingCharacters(in: .whitespacesAndNewlines)
            .replacingOccurrences(of: " ", with: "")
            .uppercased()
        let cleanURL = emailCodeURL?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.emailCodeURL = (cleanURL?.isEmpty == false) ? cleanURL : nil
        let cleanNotes = notes?.trimmingCharacters(in: .whitespacesAndNewlines)
        self.notes = (cleanNotes?.isEmpty == false) ? cleanNotes : nil
        self.updatedAt = updatedAt
    }

    public func currentTOTP(now: Date = Date()) -> (code: String, secondsRemaining: Int)? {
        guard !totpSecret.isEmpty else { return nil }
        return TOTPGenerator.generate(secretBase32: totpSecret, now: now)
    }
}

public final class CodexVaultStore: @unchecked Sendable {
    private let lock = NSLock()
    public let fileURL: URL

    public static var defaultFileURL: URL {
        SystemOps.appSupportDirectory.appendingPathComponent("codex_vault.json")
    }

    public init(fileURL: URL = CodexVaultStore.defaultFileURL) {
        self.fileURL = fileURL
    }

    public func loadAll() -> [CodexLoginCredential] {
        (try? withVaultLock { try readLocked() }) ?? []
    }

    public func credential(forEmail email: String?) -> CodexLoginCredential? {
        guard let email = email?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty else {
            return nil
        }
        return loadAll().first(where: { $0.accountId == nil && $0.email.caseInsensitiveCompare(email) == .orderedSame })
    }

    /// Supply the account's actual email, never its display label. Legacy entries
    /// are promoted on the first ID-keyed save, not during a read.
    public func credential(forAccountId id: String, email: String? = nil) -> CodexLoginCredential? {
        guard !id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        let all = loadAll()
        if let match = all.first(where: { $0.accountId == id }) { return match }
        guard let email, email.contains("@") else { return nil }
        let clean = email.trimmingCharacters(in: .whitespacesAndNewlines)
        return all.first { $0.accountId == nil && $0.email.caseInsensitiveCompare(clean) == .orderedSame }
    }

    public func remove(accountId: String) throws {
        try withVaultLock {
            var all = try readLocked()
            guard all.contains(where: { $0.accountId == accountId }) else { return }
            all.removeAll { $0.accountId == accountId }
            try writeLocked(all)
        }
    }

    public func upsert(_ cred: CodexLoginCredential) throws {
        try upsertMany([cred])
    }

    @discardableResult
    public func upsertMany(_ creds: [CodexLoginCredential]) throws -> Int {
        guard !creds.isEmpty else { return 0 }
        return try withVaultLock {
            var all = try readLocked()
            for cred in creds {
                if let id = cred.accountId, id.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    throw POSIXError(.EINVAL)
                }
                let legacy = all.firstIndex { $0.accountId == nil && $0.email.caseInsensitiveCompare(cred.email) == .orderedSame }
                let scoped = cred.accountId.flatMap { id in all.firstIndex { $0.accountId == id } }
                if let idx = scoped ?? (cred.accountId == nil || cred.email.contains("@") ? legacy : nil) {
                    all[idx] = cred
                } else {
                    all.append(cred)
                }
            }
            try writeLocked(all)
            return creds.count
        }
    }

    public func remove(email: String) throws {
        let clean = email.trimmingCharacters(in: .whitespacesAndNewlines)
        try withVaultLock {
            var all = try readLocked()
            let count = all.count
            all.removeAll { $0.accountId == nil && $0.email.caseInsensitiveCompare(clean) == .orderedSame }
            if all.count != count { try writeLocked(all) }
        }
    }

    /// Parses pipe-delimited credential lines (`email | password | totp_secret [| email_code_url]`),
    /// ignoring surrounding notes and stripping duplicated Telegram/Markdown `(http://...)` suffixes.
    public static func parseVendorLines(_ text: String) -> [CodexLoginCredential] {
        var parsed: [CodexLoginCredential] = []
        for rawLine in text.components(separatedBy: .newlines) {
            let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
            guard line.contains("|") else { continue }
            let parts = line.split(separator: "|", omittingEmptySubsequences: false)
                .map { String($0).trimmingCharacters(in: .whitespacesAndNewlines) }
            guard parts.count >= 2 else { continue }
            let email = parts[0]
            let password = parts[1]
            guard email.contains("@"), !email.contains(" "), !password.isEmpty else { continue }
            let totp = parts.count >= 3 ? parts[2] : ""
            var mailURL: String? = nil
            if parts.count >= 4 {
                let rawURL = parts[3]
                if let firstToken = rawURL.split(whereSeparator: \.isWhitespace).first {
                    let s = String(firstToken)
                    if s.lowercased().hasPrefix("http://") || s.lowercased().hasPrefix("https://") {
                        mailURL = s
                    }
                }
            }
            parsed.append(CodexLoginCredential(email: email, password: password, totpSecret: totp, emailCodeURL: mailURL))
        }
        return parsed
    }

    private func withVaultLock<T>(_ body: () throws -> T) throws -> T {
        try lock.withLock {
            let gate = try StoreLock(fileURL)
            return try withExtendedLifetime(gate, body)
        }
    }

    private func readLocked() throws -> [CodexLoginCredential] {
        var info = stat()
        guard lstat(fileURL.path, &info) == 0 else {
            if errno == ENOENT { return [] }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw POSIXError(.EINVAL) }
        return try JSONDecoder().decode([CodexLoginCredential].self, from: Data(contentsOf: fileURL))
    }

    private func writeLocked(_ creds: [CodexLoginCredential]) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(creds)
        try SystemOps.atomicReplace(path: fileURL.path, data: data, mode: 0o600)
    }
}

// MARK: - Dedicated Isolated Chromium Profile per ChatGPT Account (0700 in App Support)

public enum CodexBrowserProfileError: LocalizedError, Sendable {
    case noChromiumBrowserFound
    case launchFailed(String)

    public var errorDescription: String? {
        switch self {
        case .noChromiumBrowserFound:
            return "No Chromium browser found (install Google Chrome, Brave, or Edge to use isolated account profiles)"
        case .launchFailed(let msg):
            return "Could not launch isolated browser profile: \(msg)"
        }
    }
}

public enum CodexBrowserProfileManager {
    public static var defaultProfilesRootURL: URL {
        SystemOps.appSupportDirectory.appendingPathComponent("codex-profiles", isDirectory: true)
    }

    public static let candidateBrowserAppPaths: [String] = [
        "/Applications/Google Chrome.app",
        "/Applications/Brave Browser.app",
        "/Applications/Chromium.app",
        "/Applications/Microsoft Edge.app",
        "/Applications/Vivaldi.app"
    ]

    public static func detectInstalledBrowserApp(candidates: [String] = candidateBrowserAppPaths) -> String? {
        let fm = FileManager.default
        for path in candidates {
            var isDir: ObjCBool = false
            if fm.fileExists(atPath: path, isDirectory: &isDir), isDir.boolValue {
                return path
            }
        }
        return nil
    }

    public static func sanitizedProfileFolderName(for accountId: String) -> String {
        // Keep ordinary lowercase IDs in place. Avoid case-folding collisions on APFS.
        if accountId.range(of: "^[a-z0-9][a-z0-9_-]{0,127}\\z", options: .regularExpression) != nil {
            return accountId
        }
        return "id." + SHA256.hash(data: Data(accountId.utf8)).map { String(format: "%02x", $0) }.joined()
    }

    public static func profileDirectory(
        for accountId: String,
        rootURL: URL = defaultProfilesRootURL
    ) -> URL {
        rootURL.appendingPathComponent(sanitizedProfileFolderName(for: accountId), isDirectory: true)
    }

    /// Compatibility alias only. A cookie database does not verify a ChatGPT session.
    public static func hasSavedSession(for accountId: String, rootURL: URL = defaultProfilesRootURL) -> Bool {
        hasBrowserProfileData(for: accountId, rootURL: rootURL)
    }

    /// Local profile data exists; sign-in and server-side session validity are unknown.
    public static func hasBrowserProfileData(
        for accountId: String,
        rootURL: URL = defaultProfilesRootURL
    ) -> Bool {
        let dir = profileDirectory(for: accountId, rootURL: rootURL)
        let fm = FileManager.default
        let cookiePaths = [
            dir.appendingPathComponent("Default/Cookies").path,
            dir.appendingPathComponent("Default/Network/Cookies").path
        ]
        return cookiePaths.contains { path in
            guard let attrs = try? fm.attributesOfItem(atPath: path),
                  let size = (attrs[.size] as? NSNumber)?.int64Value else {
                return false
            }
            return size > 0
        }
    }

    /// Launches a completely isolated Chromium instance (`--user-data-dir`) for a single ChatGPT account
    /// so its trusted device cookie (`oai-did`) and web session stay preserved across re-logins without touching main Chrome.
    public static func launchIsolatedBrowser(
        for accountId: String,
        url: URL,
        rootURL: URL = defaultProfilesRootURL
    ) throws {
        guard let scheme = url.scheme?.lowercased(), scheme == "http" || scheme == "https" else {
            throw CodexBrowserProfileError.launchFailed("Unsupported URL scheme")
        }
        guard let browserApp = detectInstalledBrowserApp() else {
            throw CodexBrowserProfileError.noChromiumBrowserFound
        }
        let fm = FileManager.default
        let profileDir = profileDirectory(for: accountId, rootURL: rootURL)
        for dir in [rootURL, profileDir] {
            try fm.createDirectory(at: dir, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
            let fd = open(dir.path, O_RDONLY | O_CLOEXEC | O_DIRECTORY | O_NOFOLLOW)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { close(fd) }
            guard fchmod(fd, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }

        let res = SystemOps.runProcess("/usr/bin/open", arguments: [
            "-na", browserApp,
            "--args",
            "--user-data-dir=\(profileDir.path)",
            "--no-first-run",
            "--no-default-browser-check",
            "--",
            url.absoluteString
        ], timeout: 15)
        if res.exitCode != 0 {
            let errText = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            throw CodexBrowserProfileError.launchFailed(errText.isEmpty ? "exit \(res.exitCode)" : errText)
        }
    }

    public static func removeProfile(
        for accountId: String,
        rootURL: URL = defaultProfilesRootURL
    ) throws {
        let dir = profileDirectory(for: accountId, rootURL: rootURL)
        if FileManager.default.fileExists(atPath: dir.path) {
            try FileManager.default.removeItem(at: dir)
        }
    }
}
