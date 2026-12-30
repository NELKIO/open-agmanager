import Darwin
import Foundation

public struct AccountStore: Sendable {
    public let fileURL: URL

    public static var defaultFileURL: URL {
        SystemOps.appSupportDirectory.appendingPathComponent("accounts.json")
    }

    public init(fileURL: URL = AccountStore.defaultFileURL) {
        self.fileURL = fileURL
    }

    /// Loads the database, returning an empty database ONLY if the file does not exist.
    /// Throws on read or JSON decode errors so mutating operations never silently wipe `accounts.json`.
    private func loadOrThrowUnlocked() throws -> AccountsDatabase {
        var info = stat()
        guard lstat(fileURL.path, &info) == 0 else {
            if errno == ENOENT { return AccountsDatabase() }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            throw POSIXError(.EINVAL)
        }
        let data = try Data(contentsOf: fileURL)
        return try JSONDecoder().decode(AccountsDatabase.self, from: data)
    }

    private func saveUnlocked(_ db: AccountsDatabase) throws {
        try db.validateIdentities()
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try encoder.encode(db)
        try SystemOps.atomicReplace(path: fileURL.path, data: data, mode: 0o600)
    }

    /// Best-effort read for compatibility. Use loadChecked() when an empty result drives a decision.
    public func load() -> AccountsDatabase {
        (try? loadChecked()) ?? AccountsDatabase()
    }

    public func loadChecked() throws -> AccountsDatabase {
        let lock = try StoreLock(fileURL)
        defer { withExtendedLifetime(lock) {} }
        return try loadOrThrowUnlocked()
    }

    /// Full replacement, not a read-modify-write operation. Use mergeExisting for refresh results.
    public func save(_ db: AccountsDatabase) throws {
        let lock = try StoreLock(fileURL)
        defer { withExtendedLifetime(lock) {} }
        _ = try loadOrThrowUnlocked()
        try saveUnlocked(db)
    }

    @discardableResult
    public func upsert(_ account: ManagedAccount) throws -> AccountsDatabase {
        try upsertMany([account])
    }

    /// Atomically merges multiple account updates with a single disk read and a single fsync+rename write.
    @discardableResult
    public func upsertMany(_ accounts: [ManagedAccount]) throws -> AccountsDatabase {
        let lock = try StoreLock(fileURL)
        defer { withExtendedLifetime(lock) {} }
        var db = try loadOrThrowUnlocked()
        for account in accounts {
            guard AccountsDatabase.safeIdentifier(account.email), AccountsDatabase.safeIdentifier(account.id) else {
                throw POSIXError(.EINVAL)
            }
            let trimmedEmail = account.email.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = trimmedEmail.lowercased()
            if let idx = db.accounts.firstIndex(where: { $0.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == key }) {
                var updated = account
                updated.email = trimmedEmail
                updated.id = db.accounts[idx].id
                updated.createdAt = db.accounts[idx].createdAt
                if updated.disabled == nil {
                    updated.disabled = db.accounts[idx].disabled
                }
                db.accounts[idx] = updated
            } else {
                var cleanAccount = account
                cleanAccount.email = trimmedEmail
                cleanAccount.id = Self.uniqueID(cleanAccount.id, in: db)
                db.accounts.append(cleanAccount)
            }
        }
        try saveUnlocked(db)
        return db
    }

    private static func uniqueID(_ raw: String, in db: AccountsDatabase) -> String {
        let id = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if id.isEmpty || db.accounts.contains(where: { $0.id == id }) {
            return UUID().uuidString.lowercased()
        }
        return id
    }

    /// Background updates must still refer to the same account and credential on disk.
    private static func matchingIndex(in db: AccountsDatabase, id: String, email: String, refreshToken: String) -> Int? {
        let key = email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return db.accounts.firstIndex {
            $0.id == id && $0.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == key &&
            $0.token.refreshToken == refreshToken
        }
    }

    private static func newerToken(_ incoming: OAuthTokenData, than stored: OAuthTokenData) -> OAuthTokenData {
        guard !incoming.accessToken.isEmpty,
              stored.accessToken.isEmpty || incoming.normalizedExpiryTimestamp > stored.normalizedExpiryTimestamp else { return stored }
        var token = incoming
        let trimmed = incoming.refreshToken.trimmingCharacters(in: .whitespacesAndNewlines)
        token.refreshToken = trimmed.isEmpty ? stored.refreshToken : trimmed
        return token
    }

    private static func mergedToken(_ incoming: OAuthTokenData, over stored: OAuthTokenData, forced: Bool) -> OAuthTokenData {
        let trimmed = incoming.refreshToken.trimmingCharacters(in: .whitespacesAndNewlines)
        let rotated = !trimmed.isEmpty && trimmed != stored.refreshToken
        guard rotated || (forced && !incoming.accessToken.isEmpty) else { return newerToken(incoming, than: stored) }
        var replacement = incoming
        replacement.refreshToken = rotated ? trimmed : stored.refreshToken
        return replacement
    }

    public struct RefreshCommit: Sendable {
        public let database: AccountsDatabase
        /// Matched the originating identity and all supplied credential preconditions.
        public let matchedIDs: Set<String>
        /// The incoming token was accepted (or was already current), not superseded by expiry ordering.
        public let committedTokenIDs: Set<String>
        public let conflictedIDs: Set<String>
    }

    private static func acceptsToken(_ incoming: OAuthTokenData, result: OAuthTokenData) -> Bool {
        let refresh = incoming.refreshToken.trimmingCharacters(in: .whitespacesAndNewlines)
        return result.accessToken == incoming.accessToken && (refresh.isEmpty || refresh == result.refreshToken)
    }

    private static func mergeQuota(_ incoming: AccountQuota?, over existing: AccountQuota?, incomingHasError: Bool) -> AccountQuota? {
        guard var next = incoming else { return existing }
        guard let prev = existing else { return next }
        // Never replace a newer valid quota snapshot with an older background snapshot.
        if prev.lastUpdated > next.lastUpdated {
            return prev
        }
        // If an errored refresh carried empty quota shells, keep cached quota bars intact.
        if incomingHasError && !next.isForbidden && !next.needsVerification && next.models.isEmpty
            && next.quotaGroups.isEmpty && (!prev.models.isEmpty || !prev.quotaGroups.isEmpty) {
            return prev
        }
        if !next.isForbidden && !next.needsVerification {
            if next.groupsFetched != true && (next.groupsFetched == false || next.quotaGroups.isEmpty) && !prev.quotaGroups.isEmpty {
                next.quotaGroups = prev.quotaGroups
                next.groupsFetched = false
            }
            if incomingHasError && next.models.isEmpty && next.refreshID == nil { next.models = prev.models }
            // A successful projectless retry deliberately clears a rejected project ID.
            if incomingHasError && next.projectId == nil { next.projectId = prev.projectId }
            if next.subscriptionTier == nil {
                next.subscriptionTier = prev.subscriptionTier
                next.tierDisplayName = prev.tierDisplayName
                next.isTrial = prev.isTrial
            }
        }
        return next
    }

    /// Atomically merges refresh results without resurrecting deleted accounts or replacing newer credentials/quotas.
    @discardableResult
    public func mergeExisting(_ accounts: [ManagedAccount], expectedRefreshTokens: [String: String] = [:],
                              expectedAccessTokens: [String: String] = [:]) throws -> AccountsDatabase {
        var expected = expectedRefreshTokens
        for account in accounts where expected[account.id] == nil {
            expected[account.id] = account.token.refreshToken.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        return try mergeExistingChecked(accounts, expectedRefreshTokens: expected, expectedAccessTokens: expectedAccessTokens).database
    }

    /// Missing originating refresh tokens fail closed. Supply a rejected access token only after a forced refresh.
    public func mergeExistingChecked(_ accounts: [ManagedAccount], expectedRefreshTokens: [String: String],
                                     expectedAccessTokens: [String: String] = [:]) throws -> RefreshCommit {
        let lock = try StoreLock(fileURL)
        defer { withExtendedLifetime(lock) {} }
        var db = try loadOrThrowUnlocked()
        var matched = Set<String>(), committed = Set<String>(), conflicts = Set<String>()
        for account in accounts {
            let expectedAccess = expectedAccessTokens[account.id]
            guard let expectedRT = expectedRefreshTokens[account.id], let idx = Self.matchingIndex(
                in: db, id: account.id, email: account.email, refreshToken: expectedRT
            ), expectedAccess == nil || expectedAccess == db.accounts[idx].token.accessToken else {
                conflicts.insert(account.id)
                continue
            }
            matched.insert(account.id)
            let existing = db.accounts[idx]
            var merged = account
            merged.id = existing.id
            merged.createdAt = existing.createdAt
            merged.disabled = existing.disabled
            merged.lastUsed = max(existing.lastUsed, account.lastUsed)
            merged.token = Self.mergedToken(account.token, over: existing.token, forced: expectedAccess != nil)
            if Self.acceptsToken(account.token, result: merged.token) { committed.insert(account.id) }
            let incomingHasError = (account.lastError?.isEmpty == false)
            merged.quota = Self.mergeQuota(account.quota, over: existing.quota, incomingHasError: incomingHasError)
            // A successful quota fetch is legacy evidence of authentication, not a clock for
            // failed refreshes. In particular a cached snapshot is not a new success.
            let previous = max(existing.authResultAt ?? existing.quota?.lastUpdated ?? 0, existing.lastErrorAt ?? 0)
            let observed: Int64
            if incomingHasError {
                observed = account.lastErrorAt ?? account.authResultAt ?? 0
            } else if let explicit = account.authResultAt, explicit != existing.authResultAt {
                observed = explicit
            } else {
                let updated = account.quota?.lastUpdated ?? 0
                observed = updated > (existing.quota?.lastUpdated ?? 0) ? updated : 0
            }
            if observed > previous || (observed == previous && incomingHasError && existing.lastError == nil) {
                merged.authResultAt = observed
                if !incomingHasError { merged.lastErrorAt = nil }
            } else {
                merged.authResultAt = existing.authResultAt
                merged.lastError = existing.lastError
                merged.lastErrorAt = existing.lastErrorAt
            }
            db.accounts[idx] = merged
        }
        if !matched.isEmpty { try saveUnlocked(db) }
        return RefreshCommit(database: db, matchedIDs: matched, committedTokenIDs: committed, conflictedIDs: conflicts)
    }

    /// Atomically updates only the OAuth token (and optional lastUsed) without overwriting newer quota snapshots.
    @discardableResult
    public func updateToken(
        accountId: String,
        email: String,
        token: OAuthTokenData,
        lastUsed: Int64? = nil,
        expectedRefreshToken: String? = nil,
        expectedAccessToken: String? = nil
    ) throws -> AccountsDatabase {
        try updateTokenChecked(accountId: accountId, email: email, token: token, lastUsed: lastUsed,
                               expectedRefreshToken: expectedRefreshToken ?? token.refreshToken.trimmingCharacters(in: .whitespacesAndNewlines),
                               expectedAccessToken: expectedAccessToken).database
    }

    public func updateTokenChecked(accountId: String, email: String, token: OAuthTokenData, lastUsed: Int64? = nil,
                                   expectedRefreshToken: String, expectedAccessToken: String? = nil) throws -> RefreshCommit {
        let lock = try StoreLock(fileURL)
        defer { withExtendedLifetime(lock) {} }
        var db = try loadOrThrowUnlocked()
        guard let idx = Self.matchingIndex(in: db, id: accountId, email: email, refreshToken: expectedRefreshToken),
              expectedAccessToken == nil || expectedAccessToken == db.accounts[idx].token.accessToken else {
            return RefreshCommit(database: db, matchedIDs: [], committedTokenIDs: [], conflictedIDs: [accountId])
        }
        let result = Self.mergedToken(token, over: db.accounts[idx].token, forced: expectedAccessToken != nil)
        db.accounts[idx].token = result
        if let lastUsed { db.accounts[idx].lastUsed = max(db.accounts[idx].lastUsed, lastUsed) }
        try saveUnlocked(db)
        return RefreshCommit(database: db, matchedIDs: [accountId],
                             committedTokenIDs: Self.acceptsToken(token, result: result) ? [accountId] : [], conflictedIDs: [])
    }

    @discardableResult
    public func delete(id: String) throws -> AccountsDatabase {
        let lock = try StoreLock(fileURL)
        defer { withExtendedLifetime(lock) {} }
        var db = try loadOrThrowUnlocked()
        db.accounts.removeAll { $0.id == id }
        try saveUnlocked(db)
        return db
    }

    @discardableResult
    public func setDisabled(id: String, disabled: Bool) throws -> AccountsDatabase {
        let lock = try StoreLock(fileURL)
        defer { withExtendedLifetime(lock) {} }
        var db = try loadOrThrowUnlocked()
        if let idx = db.accounts.firstIndex(where: { $0.id == id }) {
            db.accounts[idx].disabled = disabled ? true : nil
            try saveUnlocked(db)
        }
        return db
    }

    /// Enables only the specified account and disables all other accounts (useful for burning a single account).
    @discardableResult
    public func setExclusiveEnabled(id: String) throws -> AccountsDatabase {
        let lock = try StoreLock(fileURL)
        defer { withExtendedLifetime(lock) {} }
        var db = try loadOrThrowUnlocked()
        guard db.accounts.contains(where: { $0.id == id }) else { return db }
        for i in db.accounts.indices {
            db.accounts[i].disabled = (db.accounts[i].id == id) ? nil : true
        }
        try saveUnlocked(db)
        return db
    }

    /// Re-enables all accounts in the pool.
    @discardableResult
    public func enableAllAccounts() throws -> AccountsDatabase {
        let lock = try StoreLock(fileURL)
        defer { withExtendedLifetime(lock) {} }
        var db = try loadOrThrowUnlocked()
        for i in db.accounts.indices {
            db.accounts[i].disabled = nil
        }
        try saveUnlocked(db)
        return db
    }

    // MARK: - Import from Antigravity Tools (~/.antigravity_tools/accounts/*.json)

    public static var defaultAntigravityToolsDir: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".antigravity_tools/accounts", isDirectory: true)
    }

    public static func parseAntigravityToolsAccount(data: Data) -> ManagedAccount? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let rawEmail = obj["email"] as? String, AccountsDatabase.safeIdentifier(rawEmail),
              AccountsDatabase.safeIdentifier(obj["id"] as? String ?? ""),
              !rawEmail.trimmingCharacters(in: .whitespaces).isEmpty,
              let tokenObj = obj["token"] as? [String: Any],
              let refreshToken = tokenObj["refresh_token"] as? String,
              !refreshToken.isEmpty else {
            return nil
        }

        let email = rawEmail.trimmingCharacters(in: .whitespaces)
        let accessToken = (tokenObj["access_token"] as? String) ?? ""
        let expiresIn = (tokenObj["expires_in"] as? Int) ?? 3600
        let rawExpiry = (tokenObj["expiry_timestamp"] as? NSNumber)?.int64Value ?? 0
        let expirySec = rawExpiry > 10_000_000_000 ? rawExpiry / 1000 : rawExpiry
        let tokenType = (tokenObj["token_type"] as? String) ?? "Bearer"
        let idToken = tokenObj["id_token"] as? String

        let token = OAuthTokenData(
            accessToken: accessToken,
            refreshToken: refreshToken,
            expiresIn: expiresIn,
            expiryTimestamp: expirySec,
            tokenType: tokenType,
            idToken: idToken
        )

        var quota: AccountQuota? = nil
        if let qObj = obj["quota"] as? [String: Any] {
            var models: [ModelQuota] = []
            if let rawModels = qObj["models"] as? [[String: Any]] {
                for m in rawModels {
                    guard let name = m["name"] as? String else { continue }
                    let pct = (m["percentage"] as? NSNumber)?.intValue ?? 0
                    let reset = (m["reset_time"] as? String) ?? (m["resetTime"] as? String) ?? ""
                    let disp = (m["display_name"] as? String) ?? (m["displayName"] as? String)
                    models.append(ModelQuota(name: name, displayName: disp, percentage: pct, resetTime: reset))
                }
            }
            var groups: [QuotaGroup] = []
            if let rawGroups = (qObj["quota_groups"] as? [[String: Any]]) ?? (qObj["quotaGroups"] as? [[String: Any]]) {
                for g in rawGroups {
                    let gName = (g["display_name"] as? String) ?? (g["displayName"] as? String) ?? ""
                    let gDesc = g["description"] as? String
                    var buckets: [QuotaBucket] = []
                    if let rawBuckets = g["buckets"] as? [[String: Any]] {
                        for b in rawBuckets {
                            guard let frac = (b["remaining_fraction"] as? NSNumber)?.doubleValue
                                ?? (b["remainingFraction"] as? NSNumber)?.doubleValue else { continue }
                            let bId = (b["bucket_id"] as? String) ?? (b["bucketId"] as? String) ?? ""
                            let win = (b["window"] as? String) ?? ""
                            let reset = (b["reset_time"] as? String) ?? (b["resetTime"] as? String) ?? ""
                            let bDisp = (b["display_name"] as? String) ?? (b["displayName"] as? String)
                            buckets.append(QuotaBucket(bucketId: bId, window: win, remainingFraction: frac, resetTime: reset, displayName: bDisp))
                        }
                    }
                    if !gName.isEmpty && !buckets.isEmpty {
                        groups.append(QuotaGroup(displayName: gName, description: gDesc, buckets: buckets))
                    }
                }
            }
            let tier = (qObj["subscription_tier"] as? String) ?? (qObj["subscriptionTier"] as? String)
            let projectId = (qObj["project_id"] as? String) ?? (qObj["projectId"] as? String)
            let forbidden = (qObj["is_forbidden"] as? Bool) ?? (qObj["isForbidden"] as? Bool) ?? false
            let forbiddenReason = (qObj["forbidden_reason"] as? String) ?? (qObj["forbiddenReason"] as? String)
            let updatedRaw = (qObj["last_updated"] as? NSNumber)?.int64Value
                ?? (qObj["lastUpdated"] as? NSNumber)?.int64Value
                ?? Int64(Date().timeIntervalSince1970)
            let updatedSec = updatedRaw > 10_000_000_000 ? updatedRaw / 1000 : updatedRaw

            quota = AccountQuota(
                models: models,
                quotaGroups: groups,
                subscriptionTier: tier,
                projectId: projectId,
                isForbidden: forbidden,
                forbiddenReason: forbiddenReason,
                lastUpdated: updatedSec
            )
        }

        let id = (obj["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let name = obj["name"] as? String
        let createdRaw = (obj["created_at"] as? NSNumber)?.int64Value ?? Int64(Date().timeIntervalSince1970)
        let lastUsedRaw = (obj["last_used"] as? NSNumber)?.int64Value ?? createdRaw

        return ManagedAccount(
            id: id.isEmpty ? UUID().uuidString.lowercased() : id,
            email: email,
            name: name,
            token: token,
            quota: quota,
            createdAt: createdRaw > 10_000_000_000 ? createdRaw / 1000 : createdRaw,
            lastUsed: lastUsedRaw > 10_000_000_000 ? lastUsedRaw / 1000 : lastUsedRaw
        )
    }

    public func importFromAntigravityTools(
        directory: URL = AccountStore.defaultAntigravityToolsDir
    ) throws -> (imported: Int, updated: Int, total: Int) {
        let fm = FileManager.default
        guard fm.fileExists(atPath: directory.path) else {
            return (0, 0, try loadChecked().accounts.count)
        }
        let files = try fm.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension.lowercased() == "json" }

        // Deduplicate source files by email, preferring newest lastUsed / expiryTimestamp
        var bestByEmail: [String: ManagedAccount] = [:]
        for file in files {
            guard let data = try? Data(contentsOf: file),
                  let acc = Self.parseAntigravityToolsAccount(data: data) else { continue }
            let key = acc.email.lowercased()
            if let existing = bestByEmail[key] {
                if (acc.lastUsed, acc.token.expiryTimestamp) > (existing.lastUsed, existing.token.expiryTimestamp) {
                    bestByEmail[key] = acc
                }
            } else {
                bestByEmail[key] = acc
            }
        }

        let lock = try StoreLock(fileURL)
        defer { withExtendedLifetime(lock) {} }
        var db = try loadOrThrowUnlocked()
        var imported = 0
        var updated = 0

        for (key, acc) in bestByEmail.sorted(by: { $0.key < $1.key }) {
            if let idx = db.accounts.firstIndex(where: { $0.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == key }) {
                var merged = db.accounts[idx]
                guard merged.token.refreshToken == acc.token.refreshToken else { continue }
                merged.token = Self.newerToken(acc.token, than: merged.token)
                if merged.name == nil { merged.name = acc.name }
                if merged.quota == nil { merged.quota = acc.quota }
                db.accounts[idx] = merged
                updated += 1
            } else {
                var clean = acc
                clean.id = Self.uniqueID(acc.id, in: db)
                db.accounts.append(clean)
                imported += 1
            }
        }

        if imported > 0 || updated > 0 {
            try saveUnlocked(db)
        }
        return (imported, updated, db.accounts.count)
    }

    // MARK: - Portable Batch Export / Import (Antigravity / agy accounts only, no API keys)

    public struct ExportAccountEntry: Codable, Equatable, Sendable {
        public var email: String
        public var name: String?
        public var refreshToken: String

        enum CodingKeys: String, CodingKey {
            case email
            case name
            case refreshToken = "refresh_token"
        }

        public init(email: String, name: String? = nil, refreshToken: String) {
            self.email = email
            self.name = name
            self.refreshToken = refreshToken
        }
    }

    public struct ExportBundle: Codable, Equatable, Sendable {
        public var format: String
        public var exportedAt: String
        public var accounts: [ExportAccountEntry]

        enum CodingKeys: String, CodingKey {
            case format
            case exportedAt = "exported_at"
            case accounts
        }

        public init(
            format: String = "open-ag-accounts-v1",
            exportedAt: String = ISO8601DateFormatter().string(from: Date()),
            accounts: [ExportAccountEntry]
        ) {
            self.format = format
            self.exportedAt = exportedAt
            self.accounts = accounts
        }
    }

    public struct ParsedImportEntry: Equatable, Sendable {
        public let email: String?
        public let name: String?
        public let refreshToken: String

        public init(email: String?, name: String?, refreshToken: String) {
            self.email = email
            self.name = name
            self.refreshToken = refreshToken
        }
    }

    /// Exports only Antigravity (`agy`) Google OAuth accounts (`email`, `name`, `refresh_token`).
    /// Never includes API keys, Proxy config, or Codex credentials.
    public static func exportAccountsJSON(_ accounts: [ManagedAccount]) throws -> Data {
        let entries = ManagedAccount.sortedForDisplay(accounts)
            .filter { !$0.token.refreshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }
            .map { ExportAccountEntry(email: $0.email, name: $0.name, refreshToken: $0.token.refreshToken) }
        let bundle = ExportBundle(accounts: entries)
        let encoder = JSONEncoder()
        encoder.outputFormatting = [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]
        var data = try encoder.encode(bundle)
        data.append(0x0A)
        return data
    }

    public func exportToFile(_ url: URL) throws -> Int {
        let accounts = try loadChecked().accounts
        let data = try Self.exportAccountsJSON(accounts)
        try SystemOps.atomicReplace(path: url.path, data: data, mode: 0o600)
        return accounts.filter { !$0.token.refreshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty }.count
    }

    /// Parses accounts from:
    /// 1. `open-ag-accounts-v1` export bundle
    /// 2. `AccountsDatabase` (`accounts.json`)
    /// 3. JSON array of `{email, refresh_token}` or `{email, token: {refresh_token}}`
    /// 4. Plain text lines containing `1//...` refresh tokens (optionally prefixed with `email:`)
    public static func parseImportEntries(from data: Data) -> [ParsedImportEntry] {
        var out: [ParsedImportEntry] = []
        var seenTokens = Set<String>()

        func appendEntry(email: String?, name: String?, refreshToken: String?) {
            let rt = (refreshToken ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard AccountsDatabase.safeIdentifier(email ?? ""), !rt.isEmpty, !seenTokens.contains(rt) else { return }
            seenTokens.insert(rt)
            let cleanEmail = email?.trimmingCharacters(in: .whitespacesAndNewlines)
            out.append(ParsedImportEntry(
                email: (cleanEmail?.isEmpty == false) ? cleanEmail : nil,
                name: name?.trimmingCharacters(in: .whitespacesAndNewlines),
                refreshToken: rt
            ))
        }

        // Try JSON formats first
        if let json = try? JSONSerialization.jsonObject(with: data) {
            let root = json as? [String: Any]
            let items = root?["accounts"] as? [[String: Any]] ?? json as? [[String: Any]] ?? root.map { [$0] } ?? []
            for item in items {
                guard AccountsDatabase.safeIdentifier(item["id"] as? String ?? "") else { continue }
                let token = item["token"] as? [String: Any]
                let rt = (item["refresh_token"] as? String) ?? (item["refreshToken"] as? String)
                    ?? (token?["refresh_token"] as? String) ?? (token?["refreshToken"] as? String)
                appendEntry(email: item["email"] as? String, name: item["name"] as? String, refreshToken: rt)
            }
            return out // Never reinterpret rejected JSON identities as plain-text credentials.
        }

        // Fallback: plain-text lines containing `1//...` refresh tokens
        if let text = String(data: data, encoding: .utf8) {
            for rawLine in text.components(separatedBy: .newlines) {
                let line = rawLine.trimmingCharacters(in: .whitespacesAndNewlines)
                guard !line.isEmpty, !line.hasPrefix("#") else { continue }
                if let range = line.range(of: "1//") {
                    let tokenPart = String(line[range.lowerBound...])
                        .components(separatedBy: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ",;\"'"))).first ?? ""
                    let prefix = String(line[..<range.lowerBound])
                        .trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ":;,|\"'")))
                    let isValidEmail = !prefix.isEmpty
                        && !prefix.contains(where: \.isWhitespace)
                        && prefix.rangeOfCharacter(from: CharacterSet(charactersIn: "{}[]\"'\\")) == nil
                        && prefix.range(of: #"^[^\s@]+@[^\s@]+\.[^\s@]+$"#, options: .regularExpression) != nil
                    let email = isValidEmail ? prefix : nil
                    appendEntry(email: email, name: nil, refreshToken: tokenPart)
                }
            }
        }
        return out
    }

    /// Trusted/offline imports only. Use importValidatedNamedEntries for externally supplied identities.
    public func importNamedEntries(_ entries: [ParsedImportEntry]) throws -> (imported: Int, updated: Int, total: Int) {
        try commitNamedEntries(entries, validated: [:], baseline: nil)
    }

    public enum ImportError: Error, Sendable { case invalidIdentity, identityMismatch, credentialChanged }

    /// Validate outside the file lock, then compare the original credentials again in one atomic commit.
    public func importValidatedNamedEntries(_ entries: [ParsedImportEntry]) async throws -> (imported: Int, updated: Int, total: Int) {
        try await importValidatedNamedEntries(entries) { refreshToken in
            let token = try await GoogleAPIClient.refreshAccessToken(refreshToken: refreshToken)
            let identity = try await GoogleAPIClient.fetchUserInfo(accessToken: token.accessToken)
            return (token, identity.email)
        }
    }

    func importValidatedNamedEntries(_ entries: [ParsedImportEntry],
        resolve: (String) async throws -> (OAuthTokenData, String)
    ) async throws -> (imported: Int, updated: Int, total: Int) {
        let baseline = try loadChecked()
        var validated: [String: OAuthTokenData] = [:]
        var seen = Set<String>()
        for entry in entries {
            try Task.checkCancellation()
            guard let email = entry.email, AccountsDatabase.safeIdentifier(email), !entry.refreshToken.isEmpty else {
                throw ImportError.invalidIdentity
            }
            let key = email.trimmingCharacters(in: .whitespaces).lowercased()
            guard !key.isEmpty, seen.insert(key).inserted else { throw ImportError.invalidIdentity }
            let previous = baseline.accounts.first { $0.email.trimmingCharacters(in: .whitespaces).lowercased() == key }
            if previous?.token.refreshToken == entry.refreshToken { continue }
            let (token, verifiedEmail) = try await resolve(entry.refreshToken)
            guard verifiedEmail.trimmingCharacters(in: .whitespaces).lowercased() == key else { throw ImportError.identityMismatch }
            validated[key] = token
        }
        try Task.checkCancellation()
        return try commitNamedEntries(entries, validated: validated, baseline: baseline)
    }

    private func commitNamedEntries(_ entries: [ParsedImportEntry], validated: [String: OAuthTokenData],
                                    baseline: AccountsDatabase?) throws -> (imported: Int, updated: Int, total: Int) {
        let lock = try StoreLock(fileURL)
        defer { withExtendedLifetime(lock) {} }
        var db = try loadOrThrowUnlocked()
        var imported = 0
        var updated = 0

        for entry in entries {
            guard let rawEmail = entry.email else { continue }
            guard AccountsDatabase.safeIdentifier(rawEmail) else { throw ImportError.invalidIdentity }
            let email = rawEmail.trimmingCharacters(in: .whitespaces)
            guard !email.isEmpty else { continue }
            let key = email.lowercased()
            let token = validated[key] ?? OAuthTokenData(accessToken: "", refreshToken: entry.refreshToken, expiresIn: 0, expiryTimestamp: 0)
            let idx = db.accounts.firstIndex { $0.email.trimmingCharacters(in: .whitespaces).lowercased() == key }
            if let baseline {
                let before = baseline.accounts.first { $0.email.trimmingCharacters(in: .whitespaces).lowercased() == key }
                let current = idx.map { db.accounts[$0] }
                guard before?.id == current?.id, before?.token.refreshToken == current?.token.refreshToken,
                      validated[key] != nil || current?.token.refreshToken == entry.refreshToken else {
                    throw ImportError.credentialChanged
                }
            }
            if let idx {
                var existing = db.accounts[idx]
                if existing.token.refreshToken != entry.refreshToken {
                    existing.token = token
                    existing.quota = nil
                    existing.lastError = nil
                    existing.lastErrorAt = nil
                    existing.authResultAt = nil
                }
                if existing.name == nil { existing.name = entry.name }
                db.accounts[idx] = existing
                updated += 1
            } else {
                db.accounts.append(ManagedAccount(email: email, name: entry.name, token: token))
                imported += 1
            }
        }
        if imported > 0 || updated > 0 {
            try saveUnlocked(db)
        }
        return (imported, updated, db.accounts.count)
    }
}
