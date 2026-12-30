import CryptoKit
import Darwin
import Foundation
import Security

// MARK: - Codex OAuth Storage, Multi-Account Pool, PKCE Login & Quota Tracking

public struct CodexAuthData: Codable, Equatable, Sendable {
    public var accessToken: String
    public var refreshToken: String
    public var expiresAt: Int64 // Unix seconds
    public var accountId: String?
    public var email: String?

    public init(
        accessToken: String,
        refreshToken: String,
        expiresAt: Int64 = 0,
        accountId: String? = nil,
        email: String? = nil
    ) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresAt = expiresAt
        self.accountId = accountId
        self.email = email
    }

    public var isExpiredOrExpiringSoon: Bool {
        let now = Int64(Date().timeIntervalSince1970)
        return accessToken.isEmpty || expiresAt <= now + 300
    }

    /// Stable canonical identifier for deduplicating accounts across imports and logins.
    public var canonicalAccountKey: String {
        if let acct = accountId?.trimmingCharacters(in: .whitespacesAndNewlines), !acct.isEmpty {
            return acct.lowercased()
        }
        if let em = email?.trimmingCharacters(in: .whitespacesAndNewlines), !em.isEmpty {
            return em.lowercased()
        }
        let digest = SHA256.hash(data: Data(accessToken.utf8))
        return "codex-" + digest.prefix(16).map { String(format: "%02x", $0) }.joined()
    }
}

public struct CodexQuotaSnapshot: Codable, Equatable, Sendable {
    public var planType: String?
    public var allowed: Bool
    public var limitReached: Bool
    public var primaryUsedPercent: Int? // 5h window (0...100)
    public var primaryResetAt: Int64? // Unix seconds
    public var secondaryUsedPercent: Int? // 7d window (0...100)
    public var secondaryResetAt: Int64? // Unix seconds
    public var lastUpdated: Int64 // Unix seconds
    // Persist the distinction between rounded display 100 and actual exhaustion.
    // A partial response can advance lastUpdated without observing both windows.
    // Nil means the snapshot timestamp (also true for legacy records).
    fileprivate var primaryObservedAt: Int64?
    fileprivate var secondaryObservedAt: Int64?
    fileprivate var primaryRoundedUp: Bool?
    fileprivate var secondaryRoundedUp: Bool?
    fileprivate var primaryFull: Bool { (primaryUsedPercent ?? 0) >= 100 && primaryRoundedUp != true }
    fileprivate var secondaryFull: Bool { (secondaryUsedPercent ?? 0) >= 100 && secondaryRoundedUp != true }

    public init(
        planType: String? = nil,
        allowed: Bool = true,
        limitReached: Bool = false,
        primaryUsedPercent: Int? = nil,
        primaryResetAt: Int64? = nil,
        secondaryUsedPercent: Int? = nil,
        secondaryResetAt: Int64? = nil,
        lastUpdated: Int64 = Int64(Date().timeIntervalSince1970)
    ) {
        self.planType = planType
        self.allowed = allowed
        self.limitReached = limitReached
        self.primaryUsedPercent = primaryUsedPercent
        self.primaryResetAt = primaryResetAt
        self.secondaryUsedPercent = secondaryUsedPercent
        self.secondaryResetAt = secondaryResetAt
        self.lastUpdated = lastUpdated
    }

    public func primaryRemainingPercent(now: Int64 = Int64(Date().timeIntervalSince1970)) -> Int? {
        guard let used = primaryUsedPercent else { return nil }
        if primaryRoundedUp == true && used == 100 && (primaryResetAt ?? .max) > now { return 1 }
        if let resetAt = primaryResetAt, resetAt > 0, now >= resetAt {
            return 100
        }
        return 100 - max(0, min(100, used))
    }

    public func secondaryRemainingPercent(now: Int64 = Int64(Date().timeIntervalSince1970)) -> Int? {
        guard let used = secondaryUsedPercent else { return nil }
        if secondaryRoundedUp == true && used == 100 && (secondaryResetAt ?? .max) > now { return 1 }
        if let resetAt = secondaryResetAt, resetAt > 0, now >= resetAt {
            return 100
        }
        return 100 - max(0, min(100, used))
    }

    /// Returns the real 5h reset timestamp if the 5h window timer is actively ticking
    /// (either `used > 0%` or OpenAI reported `reset_after < 5h` at observation time).
    public func activePrimaryResetAt(now: Int64 = Int64(Date().timeIntervalSince1970)) -> Int64? {
        guard let resetAt = primaryResetAt, resetAt > now else { return nil }
        let used = primaryUsedPercent ?? 0
        if used > 0 || limitReached || !allowed { return resetAt }
        let observed = primaryObservedAt ?? lastUpdated
        if observed > 0 && (resetAt - observed) < 17_940 {
            return resetAt
        }
        return nil
    }

    /// Returns the real 7d reset timestamp if the weekly window timer is actively ticking.
    public func activeSecondaryResetAt(now: Int64 = Int64(Date().timeIntervalSince1970)) -> Int64? {
        guard let resetAt = secondaryResetAt, resetAt > now else { return nil }
        let used = secondaryUsedPercent ?? 0
        if used > 0 { return resetAt }
        let observed = secondaryObservedAt ?? lastUpdated
        if observed > 0 && (resetAt - observed) < 604_200 {
            return resetAt
        }
        return nil
    }

    public func effectiveRemainingPercent(now: Int64 = Int64(Date().timeIntervalSince1970)) -> Int {
        if isExhausted(now: now) { return 0 }
        let p = primaryRemainingPercent(now: now)
        let s = secondaryRemainingPercent(now: now)
        switch (p, s) {
        case (let a?, let b?): return min(a, b)
        case (let a?, nil): return a
        case (nil, let b?): return b
        case (nil, nil): return allowed && !limitReached ? 100 : 0
        }
    }

    public func nextBlockingResetAt(now: Int64 = Int64(Date().timeIntervalSince1970)) -> Int64? {
        var resets: [Int64] = []
        if let p = primaryRemainingPercent(now: now), p == 0, let r = primaryResetAt, r > now {
            resets.append(r)
        }
        if let s = secondaryRemainingPercent(now: now), s == 0, let r = secondaryResetAt, r > now {
            resets.append(r)
        }
        if resets.isEmpty && (limitReached || !allowed) && !primaryFull && !secondaryFull {
            if let r = primaryResetAt, r > now { resets.append(r) }
            if let r = secondaryResetAt, r > now { resets.append(r) }
            return resets.min()
        }
        return resets.max()
    }

    public func isExhausted(now: Int64 = Int64(Date().timeIntervalSince1970)) -> Bool {
        if let p = primaryRemainingPercent(now: now), p == 0 {
            return true
        }
        if let s = secondaryRemainingPercent(now: now), s == 0 {
            return true
        }
        // A resolved 5h limit must not remain blocked until the unrelated weekly reset.
        if primaryFull || secondaryFull { return false }
        if limitReached || !allowed {
            let earliest = [primaryResetAt, secondaryResetAt].compactMap { $0 }.filter { $0 > 0 }.min()
            if let earliest { return earliest > now }
            let (elapsed, overflow) = now.subtractingReportingOverflow(lastUpdated)
            return overflow ? now < lastUpdated : elapsed < 18_000
        }
        return false
    }
}

public struct CodexAccount: Codable, Identifiable, Equatable, Sendable {
    public var id: String
    public var auth: CodexAuthData
    public var quota: CodexQuotaSnapshot?
    public var disabled: Bool
    public var cooldownUntil: Int64? // Unix seconds (set on 429 / usage limit)
    public var lastError: String?
    public var lastUsed: Int64?
    public var supportedModels: [String]?
    public var unsupportedModels: [String]?

    public init(
        id: String? = nil,
        auth: CodexAuthData,
        quota: CodexQuotaSnapshot? = nil,
        disabled: Bool = false,
        cooldownUntil: Int64? = nil,
        lastError: String? = nil,
        lastUsed: Int64? = nil,
        supportedModels: [String]? = nil,
        unsupportedModels: [String]? = nil
    ) {
        self.id = id ?? auth.canonicalAccountKey
        self.auth = auth
        self.quota = quota
        self.disabled = disabled
        self.cooldownUntil = cooldownUntil
        self.lastError = lastError
        self.lastUsed = lastUsed
        self.supportedModels = supportedModels
        self.unsupportedModels = unsupportedModels
    }

    public var displayEmail: String {
        if let email = auth.email?.trimmingCharacters(in: .whitespacesAndNewlines), !email.isEmpty {
            return email
        }
        if let acct = auth.accountId?.trimmingCharacters(in: .whitespacesAndNewlines), !acct.isEmpty {
            return "ChatGPT (\(acct.prefix(8)))"
        }
        return "ChatGPT"
    }

    public var normalizedPlan: String? {
        guard let raw = quota?.planType?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return nil
        }
        return raw.uppercased()
    }

    public var tierScore: Int {
        switch normalizedPlan {
        case "PRO": return 1200
        case "TEAM", "ENTERPRISE", "EDU": return 1100
        case "PLUS": return 1000
        case "FREE": return 200
        default: return 800
        }
    }

    public func isInCooldown(now: Int64 = Int64(Date().timeIntervalSince1970)) -> Bool {
        if let cd = cooldownUntil, cd > now { return true }
        return false
    }

    public func isQuotaExhausted(now: Int64 = Int64(Date().timeIntervalSince1970)) -> Bool {
        quota?.isExhausted(now: now) ?? false
    }

    public func effectiveRemainingPercent(now: Int64 = Int64(Date().timeIntervalSince1970)) -> Int {
        if isInCooldown(now: now) { return 0 }
        return quota?.effectiveRemainingPercent(now: now) ?? 100
    }

    public func nextResetAt(now: Int64 = Int64(Date().timeIntervalSince1970)) -> Int64? {
        let qReset = quota?.nextBlockingResetAt(now: now)
        let cd = (cooldownUntil ?? 0) > now ? cooldownUntil : nil
        switch (qReset, cd) {
        case (let a?, let b?): return max(a, b)
        case (let a?, nil): return a
        case (nil, let b?): return b
        case (nil, nil): return nil
        }
    }

    public var isAuthRevoked: Bool {
        guard let err = lastError?.lowercased(), !err.isEmpty else { return false }
        return CodexAuthStore.permanentCodes.contains(where: { err.contains($0) })
            || err.contains("invalidated oauth")
            || err.contains("invalid_grant")
            || err.contains("refresh_token_reused")
            || err.contains("http 401")
            || err.contains("http 403")
            || err.contains("token refresh failed")
    }

    public func isHealthyForUse(now: Int64 = Int64(Date().timeIntervalSince1970)) -> Bool {
        !disabled && !auth.accessToken.isEmpty && !isAuthRevoked && !isInCooldown(now: now) && !isQuotaExhausted(now: now)
    }

    /// Checks whether this ChatGPT account can serve `model` based on its discovered `/codex/models` catalog,
    /// runtime `model_not_in_accessible_catalog` rejections, and plan tier (`FREE` accounts only get Luna/mini models).
    public func supportsModel(_ model: String?) -> Bool {
        guard let raw = model?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return true
        }
        let lower = raw.lowercased()
        if let unsupported = unsupportedModels,
           unsupported.contains(where: { $0.lowercased() == lower }) {
            return false
        }
        if let supported = supportedModels, !supported.isEmpty {
            return supported.contains(where: { $0.lowercased() == lower })
        }
        // Fallback before per-account catalog is fetched: ChatGPT FREE accounts never have Astra/Sol/Terra/Pro Codex models
        if normalizedPlan == "FREE" {
            if lower.contains("astra") || lower.contains("sol") || lower.contains("terra")
                || lower.contains("codex") || lower.contains("pro") {
                return false
            }
        }
        return true
    }

    public func matchesIdentity(of otherAuth: CodexAuthData) -> Bool {
        if let a = auth.accountId?.trimmingCharacters(in: .whitespacesAndNewlines), !a.isEmpty,
           let b = otherAuth.accountId?.trimmingCharacters(in: .whitespacesAndNewlines), !b.isEmpty {
            return a.caseInsensitiveCompare(b) == .orderedSame
        }
        if let a = auth.email?.trimmingCharacters(in: .whitespacesAndNewlines), !a.isEmpty,
           let b = otherAuth.email?.trimmingCharacters(in: .whitespacesAndNewlines), !b.isEmpty {
            return a.caseInsensitiveCompare(b) == .orderedSame
        }
        return auth.accessToken == otherAuth.accessToken || id.caseInsensitiveCompare(otherAuth.canonicalAccountKey) == .orderedSame
    }
}

public struct CodexAccountsDatabase: Codable, Equatable, Sendable {
    public var version: Int
    public var activeAccountId: String?
    public var accounts: [CodexAccount]

    public init(version: Int = 1, activeAccountId: String? = nil, accounts: [CodexAccount] = []) {
        self.version = version
        self.activeAccountId = activeAccountId
        self.accounts = accounts
    }
}

/// PKCE OAuth 2.0 helper for signing into additional ChatGPT Plus/Pro accounts in a browser
/// without touching `~/.codex/auth.json` or logging out of Codex Desktop.
public struct CodexPKCESession: Sendable {
    public let codeVerifier: String
    public let codeChallenge: String
    public let redirectURI: String
    public let state: String
    public let authorizeURL: URL

    public init(redirectURI: String, state: String, forceLoginPrompt: Bool = true) {
        let verifier = Self.generateCodeVerifier()
        let challenge = Self.computeS256Challenge(for: verifier)
        self.codeVerifier = verifier
        self.codeChallenge = challenge
        self.redirectURI = redirectURI
        self.state = state

        var comps = URLComponents(string: "https://auth.openai.com/oauth/authorize")!
        var items: [URLQueryItem] = [
            URLQueryItem(name: "response_type", value: "code"),
            URLQueryItem(name: "client_id", value: CodexAuthStore.clientID),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "scope", value: "openid profile email offline_access"),
            URLQueryItem(name: "code_challenge", value: challenge),
            URLQueryItem(name: "code_challenge_method", value: "S256"),
            URLQueryItem(name: "id_token_add_organizations", value: "true"),
            URLQueryItem(name: "codex_cli_simplified_flow", value: "true"),
            URLQueryItem(name: "originator", value: "codex_cli_rs"),
            URLQueryItem(name: "state", value: state)
        ]
        if forceLoginPrompt {
            items.append(URLQueryItem(name: "prompt", value: "login"))
        }
        comps.queryItems = items
        self.authorizeURL = comps.url!
    }

    public static func generateCodeVerifier() -> String {
        var bytes = [UInt8](repeating: 0, count: 32)
        let status = SecRandomCopyBytes(kSecRandomDefault, bytes.count, &bytes)
        if status != errSecSuccess {
            for i in bytes.indices { bytes[i] = UInt8.random(in: 0...255) }
        }
        return base64URLEncode(Data(bytes))
    }

    public static func computeS256Challenge(for verifier: String) -> String {
        let digest = SHA256.hash(data: Data(verifier.utf8))
        return base64URLEncode(Data(digest))
    }

    private static func base64URLEncode(_ data: Data) -> String {
        data.base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
    }
}

public enum CodexError: LocalizedError, Sendable {
    case notAuthenticated
    case refreshFailed(String)
    case httpError(status: Int, message: String)

    public var errorDescription: String? {
        switch self {
        case .notAuthenticated:
            return "Codex OAuth token not found — sign in with ChatGPT or import ~/.codex/auth.json"
        case .refreshFailed(let msg):
            return "Codex token refresh failed: \(msg)"
        case .httpError(let status, let msg):
            return "Codex HTTP \(status): \(msg)"
        }
    }
}

public final class CodexAuthStore: @unchecked Sendable {
    public static let clientID = "app_EMoamEEZ73f0CkXaXp7hrann"
    public static let oauthCallbackPort: UInt16 = 1455
    public static let tokenEndpoint = URL(string: "https://auth.openai.com/oauth/token")!
    public static let responsesEndpoint = URL(string: "https://chatgpt.com/backend-api/codex/responses")!
    public static let modelsEndpoint = URL(string: "https://chatgpt.com/backend-api/codex/models?client_version=0.177.3")!
    public static let usageEndpoint = URL(string: "https://chatgpt.com/backend-api/wham/usage")!

    private let lock = NSLock()
    private var catalogGeneration = UUID()
    private var inFlightRefreshTasks: [String: Task<CodexAuthData, Error>] = [:]
    public let fileURL: URL
    public let accountsFileURL: URL
    public let modelsFileURL: URL
    private let homeDirectory: URL

    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 60
        cfg.httpShouldSetCookies = false
        cfg.httpCookieStorage = nil
        cfg.urlCache = nil
        return URLSession(configuration: cfg)
    }()

    public static var defaultFileURL: URL {
        SystemOps.appSupportDirectory.appendingPathComponent("codex_auth.json")
    }

    public static var defaultAccountsFileURL: URL {
        SystemOps.appSupportDirectory.appendingPathComponent("codex_accounts.json")
    }

    public static var defaultModelsFileURL: URL {
        SystemOps.appSupportDirectory.appendingPathComponent("codex_models.json")
    }

    public init(
        fileURL: URL = CodexAuthStore.defaultFileURL,
        accountsFileURL: URL? = nil,
        modelsFileURL: URL? = nil,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) {
        self.fileURL = fileURL
        if let accountsFileURL {
            self.accountsFileURL = accountsFileURL
        } else {
            self.accountsFileURL = fileURL.deletingLastPathComponent().appendingPathComponent("codex_accounts.json")
        }
        if let modelsFileURL {
            self.modelsFileURL = modelsFileURL
        } else {
            self.modelsFileURL = fileURL.deletingLastPathComponent().appendingPathComponent("codex_models.json")
        }
        self.homeDirectory = homeDirectory
    }

    // MARK: - Multi-Account Pool Management

    private func withStoreLock<T>(_ body: () throws -> T) throws -> T {
        try lock.withLock {
            let gate = try StoreLock(accountsFileURL)
            return try withExtendedLifetime(gate, body)
        }
    }

    public func loadDatabase() -> CodexAccountsDatabase {
        (try? withStoreLock { loadOrMigrateDatabaseLocked() }) ?? CodexAccountsDatabase()
    }

    public func loadAccounts() -> [CodexAccount] {
        loadDatabase().accounts
    }

    public func activeAccountId() -> String? {
        loadDatabase().activeAccountId
    }

    /// Returns enabled accounts eligible for `modelHint`, ordered for proxy routing:
    /// 1. Higher subscription tier FIRST (`pro > team > plus > free`) so a Free account never stays sticky over a recovered Plus/Pro account.
    /// 2. Within the same tier, sticky `activeAccountId` FIRST (if healthy) to preserve OpenAI prompt caching without ping-ponging.
    /// 3. Remaining quota (min 5h/7d), then 5h quota.
    /// 4. If ALL eligible accounts are currently in cooldown or 0%, returns the single eligible account with the earliest reset time.
    public func rankedCandidateAccounts(
        forModel modelHint: String? = nil,
        now: Int64 = Int64(Date().timeIntervalSince1970)
    ) -> [CodexAccount] {
        let db = loadDatabase()
        return Self.rankAccounts(db.accounts, activeAccountId: db.activeAccountId, modelHint: modelHint, now: now)
    }

    public static func rankAccounts(
        _ accounts: [CodexAccount],
        activeAccountId: String?,
        modelHint: String? = nil,
        now: Int64 = Int64(Date().timeIntervalSince1970)
    ) -> [CodexAccount] {
        var seen = Set<String>()
        let enabled = accounts.filter { !$0.disabled && !$0.auth.accessToken.isEmpty && !$0.isAuthRevoked && seen.insert($0.id).inserted }
        guard !enabled.isEmpty else { return [] }

        let modelEligible = enabled.filter { $0.supportsModel(modelHint) }
        guard !modelEligible.isEmpty else { return [] }

        let healthy = modelEligible.filter { $0.isHealthyForUse(now: now) }
        if !healthy.isEmpty {
            let sorted = healthy.sorted { a, b in
                if a.tierScore != b.tierScore { return a.tierScore > b.tierScore }
                let aSticky = (activeAccountId != nil && a.id == activeAccountId)
                let bSticky = (activeAccountId != nil && b.id == activeAccountId)
                if aSticky != bSticky { return aSticky }
                let ra = a.effectiveRemainingPercent(now: now)
                let rb = b.effectiveRemainingPercent(now: now)
                if ra != rb { return ra > rb }
                let pa = a.quota?.primaryRemainingPercent(now: now) ?? 100
                let pb = b.quota?.primaryRemainingPercent(now: now) ?? 100
                if pa != pb { return pa > pb }
                return a.displayEmail.localizedCaseInsensitiveCompare(b.displayEmail) == .orderedAscending
            }
            return sorted
        }

        // Probe only the earliest reset, never a revoked account. Do not fan out across known blocks.
        let fallback = modelEligible.sorted { a, b in
            let ra = a.nextResetAt(now: now) ?? Int64.max
            let rb = b.nextResetAt(now: now) ?? Int64.max
            if ra != rb { return ra < rb }
            if a.tierScore != b.tierScore { return a.tierScore > b.tierScore }
            return a.displayEmail.localizedCaseInsensitiveCompare(b.displayEmail) == .orderedAscending
        }
        return Array(fallback.prefix(1))
    }

    @discardableResult
    public func upsertAccount(
        auth: CodexAuthData,
        quota: CodexQuotaSnapshot? = nil,
        makeActive: Bool = false
    ) throws -> CodexAccount {
        try withStoreLock {
            var db = loadOrMigrateDatabaseLocked()
            let saved = upsertLocked(auth: auth, quota: quota, makeActive: makeActive, into: &db)
            try saveDatabaseLocked(db)
            if db.activeAccountId == saved.id || db.accounts.count == 1 {
                try? saveLegacyLocked(saved.auth)
            }
            return saved
        }
    }

    public func removeAccount(id: String) throws {
        try withStoreLock {
            var db = loadOrMigrateDatabaseLocked()
            db.accounts.removeAll { $0.id == id }
            if db.activeAccountId == id {
                db.activeAccountId = db.accounts.first(where: { !$0.disabled })?.id ?? db.accounts.first?.id
            }
            try saveDatabaseLocked(db)
            if let active = db.accounts.first(where: { $0.id == db.activeAccountId }) ?? db.accounts.first {
                try? saveLegacyLocked(active.auth)
            } else if !legacyAliasesPool {
                try? FileManager.default.removeItem(at: fileURL)
            }
        }
    }

    public func setAccountDisabled(id: String, disabled: Bool) throws {
        try withStoreLock {
            var db = loadOrMigrateDatabaseLocked()
            guard let idx = db.accounts.firstIndex(where: { $0.id == id }) else { return }
            db.accounts[idx].disabled = disabled
            if disabled && db.activeAccountId == id {
                db.activeAccountId = db.accounts.first(where: { !$0.disabled })?.id
            } else if !disabled && db.activeAccountId == nil {
                db.activeAccountId = id
            }
            try saveDatabaseLocked(db)
        }
    }

    public func setActiveAccount(id: String) throws {
        try withStoreLock {
            var db = loadOrMigrateDatabaseLocked()
            guard let acc = db.accounts.first(where: { $0.id == id }) else { return }
            db.activeAccountId = acc.id
            try saveDatabaseLocked(db)
            try? saveLegacyLocked(acc.auth)
        }
    }

    public func recordSuccess(
        accountId: String,
        quotaUpdate: CodexQuotaSnapshot? = nil,
        now: Int64 = Int64(Date().timeIntervalSince1970)
    ) {
        try? withStoreLock {
            try recordSuccessLocked(accountId: accountId, quotaUpdate: quotaUpdate, now: now)
        }
    }

    // Parallel responses can share the same second. Merge each still-live window independently.
    private static func mergedQuota(_ incoming: CodexQuotaSnapshot, current: CodexQuotaSnapshot?, now: Int64) -> CodexQuotaSnapshot {
        guard let current else { return incoming }
        let late = incoming.lastUpdated < current.lastUpdated
        let older = late ? incoming : current
        var result = late ? current : incoming
        result.planType = result.planType ?? older.planType
        let latest = result.lastUpdated
        func merge(_ used: inout Int?, _ reset: inout Int64?, _ rounded: inout Bool?, _ observed: inout Int64?,
                   _ oldUsed: Int?, _ oldReset: Int64?, _ oldRounded: Bool?, _ oldObserved: Int64?) {
            guard (oldReset ?? .max) > now else { return }
            let time = observed ?? latest
            let otherTime = oldObserved ?? older.lastUpdated
            let tied = time == otherTime
            if let oldUsed, (used != nil && otherTime > time) ||
                (used == nil && (reset == nil || reset == oldReset)) ||
                (tied && (oldUsed > (used ?? 0) || (oldUsed == used && oldRounded != true))) {
                used = oldUsed
                rounded = oldRounded
                reset = oldReset ?? ((reset ?? .max) > now ? reset : nil)
                observed = otherTime == latest ? nil : otherTime
            } else if reset == nil && (tied || oldUsed != 100 || oldRounded == true) {
                reset = oldReset
            }
        }
        merge(&result.primaryUsedPercent, &result.primaryResetAt, &result.primaryRoundedUp, &result.primaryObservedAt,
              older.primaryUsedPercent, older.primaryResetAt, older.primaryRoundedUp, older.primaryObservedAt)
        merge(&result.secondaryUsedPercent, &result.secondaryResetAt, &result.secondaryRoundedUp, &result.secondaryObservedAt,
              older.secondaryUsedPercent, older.secondaryResetAt, older.secondaryRoundedUp, older.secondaryObservedAt)
        return result
    }

    private func recordSuccessLocked(accountId: String, quotaUpdate: CodexQuotaSnapshot?, now: Int64) throws {
        var db = loadOrMigrateDatabaseLocked()
        guard let idx = db.accounts.firstIndex(where: { $0.id == accountId }) else { return }
        let original = db.accounts[idx]
        let previousActive = db.activeAccountId
        db.accounts[idx].lastUsed = max(now, original.lastUsed ?? 0)
        // A concurrent request may already have recorded a revocation or a quota block.
        let blocked = db.accounts[idx].isInCooldown(now: now) || db.accounts[idx].isAuthRevoked
        if !blocked {
            db.accounts[idx].cooldownUntil = nil
            db.accounts[idx].lastError = nil
        }
        if !blocked, let quotaUpdate {
            let q = Self.mergedQuota(quotaUpdate, current: original.quota, now: now)
            db.accounts[idx].quota = q
            if q.isExhausted(now: now), let r = q.nextBlockingResetAt(now: now) {
                db.accounts[idx].cooldownUntil = max(db.accounts[idx].cooldownUntil ?? 0, r)
            }
        }
        let active = db.accounts.first { $0.id == db.activeAccountId }
        // Promote serving account into sticky pointer whenever the current sticky account is unhealthy
        // (rankAccounts still strictly prioritizes tierScore, so a higher-tier account reclaims priority on recovery).
        if db.accounts[idx].isHealthyForUse(now: now),
           active?.isHealthyForUse(now: now) != true {
            db.activeAccountId = accountId
        }
        let needsBackup = previousActive != db.activeAccountId || original.cooldownUntil != db.accounts[idx].cooldownUntil
            || original.normalizedPlan != db.accounts[idx].normalizedPlan
        if original != db.accounts[idx] || needsBackup || !loadedPrimary {
            try saveDatabaseLocked(db, rotateBackup: needsBackup)
        }
    }

    public func recordRateLimit(
        accountId: String,
        resetAt: Int64?,
        error: String,
        quotaUpdate: CodexQuotaSnapshot? = nil,
        now: Int64 = Int64(Date().timeIntervalSince1970)
    ) {
        try? withStoreLock {
            try recordRateLimitLocked(accountId: accountId, resetAt: resetAt, error: error, quotaUpdate: quotaUpdate, now: now)
        }
    }

    private func recordRateLimitLocked(
        accountId: String, resetAt: Int64?, error: String, quotaUpdate: CodexQuotaSnapshot?, now: Int64
    ) throws {
        var db = loadOrMigrateDatabaseLocked()
        guard let idx = db.accounts.firstIndex(where: { $0.id == accountId }) else { return }
        let fallbackCooldown = now + 300 // 5m fallback if server gave no reset timestamp
        let current = db.accounts[idx].quota
        let latest = quotaUpdate.map { Self.mergedQuota($0, current: current, now: now) } ?? current
        let blockingReset = latest?.nextBlockingResetAt(now: now)
        let effectiveReset = max(blockingReset ?? 0, resetAt ?? blockingReset ?? fallbackCooldown, now + 15)
        db.accounts[idx].cooldownUntil = max(db.accounts[idx].cooldownUntil ?? 0, effectiveReset)
        if !db.accounts[idx].isAuthRevoked {
            db.accounts[idx].lastError = String(error.prefix(180))
        }
        if var q = latest {
            q.limitReached = true
            q.allowed = false
            let previousTime = q.lastUpdated
            q.lastUpdated = max(q.lastUpdated, now)
            if q.lastUpdated > previousTime {
                if q.primaryUsedPercent != nil && !q.primaryFull { q.primaryObservedAt = q.primaryObservedAt ?? previousTime }
                if q.secondaryUsedPercent != nil && !q.secondaryFull { q.secondaryObservedAt = q.secondaryObservedAt ?? previousTime }
            }
            if q.primaryFull { q.primaryObservedAt = nil }
            if q.secondaryFull { q.secondaryObservedAt = nil }
            if !q.primaryFull && !q.secondaryFull {
                // No window identified: bound the synthetic block to the reported retry time.
                q.primaryUsedPercent = 100
                q.primaryRoundedUp = nil
                q.primaryObservedAt = nil
                q.primaryResetAt = effectiveReset
            } else {
                if q.primaryFull && (q.primaryResetAt ?? 0) <= now { q.primaryResetAt = effectiveReset }
                if q.secondaryFull && (q.secondaryResetAt ?? 0) <= now { q.secondaryResetAt = effectiveReset }
            }
            db.accounts[idx].quota = q
        } else {
            db.accounts[idx].quota = CodexQuotaSnapshot(
                allowed: false,
                limitReached: true,
                primaryUsedPercent: 100,
                primaryResetAt: effectiveReset,
                lastUpdated: now
            )
        }
        // Rotate sticky pointer to the highest-ranked healthy account (rankAccounts always prefers higher tier first,
        // so Pro->Plus failover stays sticky on one Plus account instead of ping-ponging and busting prompt caches).
        if db.activeAccountId == accountId {
            if let next = Self.rankAccounts(db.accounts, activeAccountId: nil, now: now)
                .first(where: { $0.id != accountId && $0.isHealthyForUse(now: now) }) {
                db.activeAccountId = next.id
            }
        }
        try saveDatabaseLocked(db)
    }

    public func recordUnsupportedModel(accountId: String, model: String) {
        let trimmed = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !trimmed.isEmpty else { return }
        try? withStoreLock {
            var db = loadOrMigrateDatabaseLocked()
            guard let idx = db.accounts.firstIndex(where: { $0.id == accountId }) else { return }
            var list = db.accounts[idx].unsupportedModels ?? []
            guard !list.contains(where: { $0.lowercased() == trimmed }) else { return }
            list.append(trimmed)
            db.accounts[idx].unsupportedModels = list
            try saveDatabaseLocked(db)
        }
    }

    public func updateSupportedModels(accountId: String, modelSlugs: [String]) {
        guard !modelSlugs.isEmpty else { return }
        try? withStoreLock {
            try updateSupportedModelsLocked(accountId: accountId, modelSlugs: modelSlugs, database: loadOrMigrateDatabaseLocked())
        }
    }

    private func updateSupportedModelsLocked(accountId: String, modelSlugs: [String], database: CodexAccountsDatabase) throws {
        guard !modelSlugs.isEmpty, let idx = database.accounts.firstIndex(where: { $0.id == accountId }) else { return }
        var db = database
        db.accounts[idx].supportedModels = modelSlugs
        if let unsupported = db.accounts[idx].unsupportedModels {
            let slugSet = Set(modelSlugs.map { $0.lowercased() })
            let remaining = unsupported.filter { !slugSet.contains($0.lowercased()) }
            db.accounts[idx].unsupportedModels = remaining.isEmpty ? nil : remaining
        }
        try saveDatabaseLocked(db)
    }

    public func recordAuthError(accountId: String, error: String, expectedAccessToken: String? = nil) {
        try? withStoreLock {
            var db = loadOrMigrateDatabaseLocked()
            guard let idx = db.accounts.firstIndex(where: { $0.id == accountId }),
                  expectedAccessToken == nil || db.accounts[idx].auth.accessToken == expectedAccessToken else { return }
            db.accounts[idx].lastError = String(error.prefix(180))
            // Immediately rotate sticky active pointer away from a revoked/broken account
            if db.activeAccountId == accountId {
                let now = Int64(Date().timeIntervalSince1970)
                if let next = Self.rankAccounts(db.accounts, activeAccountId: nil, now: now)
                    .first(where: { $0.id != accountId && $0.isHealthyForUse(now: now) }) {
                    db.activeAccountId = next.id
                }
            }
            try saveDatabaseLocked(db)
        }
    }

    public func updateQuota(accountId: String, quota: CodexQuotaSnapshot, preserveCooldown: Bool = false) {
        updateQuota(accountId: accountId, quota: quota, now: Int64(Date().timeIntervalSince1970), preserveCooldown: preserveCooldown)
    }

    public func updateQuota(accountId: String, quota: CodexQuotaSnapshot, now: Int64, preserveCooldown: Bool = false) {
        try? withStoreLock {
            var db = loadOrMigrateDatabaseLocked()
            guard let idx = db.accounts.firstIndex(where: { $0.id == accountId }) else { return }
            let previous = db.accounts[idx]
            let current = previous.quota
            let quota = Self.mergedQuota(quota, current: current, now: now)
            db.accounts[idx].quota = quota
            if quota.isExhausted(now: now) {
                if let r = quota.nextBlockingResetAt(now: now) {
                    db.accounts[idx].cooldownUntil = max(db.accounts[idx].cooldownUntil ?? 0, r)
                }
            } else if !preserveCooldown && quota.lastUpdated > (current?.lastUpdated ?? 0) {
                db.accounts[idx].cooldownUntil = nil
                if !db.accounts[idx].isAuthRevoked { db.accounts[idx].lastError = nil }
            }
            if previous != db.accounts[idx] || !loadedPrimary {
                try saveDatabaseLocked(db, rotateBackup: previous.cooldownUntil != db.accounts[idx].cooldownUntil
                    || previous.normalizedPlan != db.accounts[idx].normalizedPlan)
            }
        }
    }

    // MARK: - Backward-Compatible Single-Account APIs

    public func loadBestAvailable() -> CodexAuthData? {
        let db = loadDatabase()
        if let activeId = db.activeAccountId,
           let acc = db.accounts.first(where: { $0.id == activeId }) {
            return acc.auth
        }
        return db.accounts.first?.auth
    }

    @discardableResult
    public func importFromExternalSources() -> CodexAuthData? {
        try? withStoreLock { try importFromExternalSourcesLocked() }
    }

    private func importFromExternalSourcesLocked() throws -> CodexAuthData? {
        var external: [CodexAuthData] = []
        if let ccp = Self.parseCCPAuthFile(homeDirectory.appendingPathComponent(".config/claude-code-proxy/codex/auth.json")) {
            external.append(ccp)
        }
        if let cli = Self.parseCodexCLIAuthFile(homeDirectory.appendingPathComponent(".codex/auth.json")) {
            external.append(cli)
        }
        guard !external.isEmpty else {
            return loadOrMigrateDatabaseLocked().accounts.first?.auth
        }

        var db = loadOrMigrateDatabaseLocked()
        var lastImported: CodexAccount?
        for item in external {
            lastImported = upsertLocked(auth: item, quota: nil, makeActive: db.accounts.isEmpty, into: &db)
        }
        try saveDatabaseLocked(db)
        if let active = db.accounts.first(where: { $0.id == db.activeAccountId }) ?? lastImported {
            try? saveLegacyLocked(active.auth)
            return active.auth
        }
        return lastImported?.auth
    }

    public func save(_ auth: CodexAuthData) throws {
        _ = try upsertAccount(auth: auth, quota: nil, makeActive: false)
    }

    /// Ensures a fresh Codex OAuth access token for the best/active account (backward-compatible helper).
    public func ensureFreshAuth(forceRefresh: Bool = false) async throws -> CodexAuthData {
        let candidates = rankedCandidateAccounts()
        guard let first = candidates.first else {
            throw CodexError.notAuthenticated
        }
        return try await ensureFreshAuth(forAccountId: first.id, forceRefresh: forceRefresh)
    }

    /// A queued failover may have been paused, removed or put in cooldown since initial ranking.
    func proxyAuth(for candidate: CodexAccount, model: String, failedAccessToken: String? = nil) async throws -> CodexAuthData {
        func eligible() throws -> CodexAccount {
            guard let account = loadAccounts().first(where: { $0.id == candidate.id }),
                  !account.disabled, !account.isAuthRevoked, account.supportsModel(model),
                  account.isHealthyForUse() || !candidate.isHealthyForUse() else { throw CodexError.notAuthenticated }
            return account
        }
        let account = try eligible()
        let refreshing = lock.withLock { inFlightRefreshTasks[account.id] != nil }
        if failedAccessToken == nil && !account.auth.isExpiredOrExpiringSoon && !refreshing { return account.auth }
        _ = try await ensureFreshAuth(forAccountId: account.id, forceRefresh: failedAccessToken != nil, failedAccessToken: failedAccessToken)
        return try eligible().auth
    }

    /// Ensures a fresh Codex OAuth access token for a specific account using per-account single-flight coalescing
    /// so concurrent requests never race on OpenAI's single-use rotating refresh tokens.
    public func ensureFreshAuth(
        forAccountId accountId: String, forceRefresh: Bool = false, failedAccessToken: String? = nil
    ) async throws -> CodexAuthData {
        enum Resolution {
            case immediate(CodexAuthData)
            case task(Task<CodexAuthData, Error>)
        }

        let resolution: Resolution = try withStoreLock {
            if let existingTask = inFlightRefreshTasks[accountId] {
                return .task(existingTask)
            }
            let db = loadOrMigrateDatabaseLocked()
            guard let latest = db.accounts.first(where: { $0.id == accountId })?.auth else {
                throw CodexError.notAuthenticated
            }
            let alreadyReplaced = failedAccessToken.map { !$0.isEmpty && $0 != latest.accessToken } ?? false
            if (!forceRefresh || alreadyReplaced) && !latest.isExpiredOrExpiringSoon {
                return .immediate(latest)
            }
            let newTask = Task<CodexAuthData, Error> {
                defer { self.clearInFlightRefreshTask(for: accountId) }
                // Only the account gate spans network I/O. Re-read after waiting for another process.
                let gate = try await self.acquireRefreshLock(for: accountId)
                defer { withExtendedLifetime(gate) {} }
                let seed = try self.withStoreLock {
                    let db = self.loadOrMigrateDatabaseLocked()
                    guard let current = db.accounts.first(where: { $0.id == accountId })?.auth else {
                        throw CodexError.notAuthenticated
                    }
                    if current.accessToken != latest.accessToken && !current.isExpiredOrExpiringSoon { return current }
                    return try self.adoptNewerExternalTokenLocked(forAccountId: accountId, in: db) ?? current
                }
                let rotated = seed.accessToken != latest.accessToken || seed.refreshToken != latest.refreshToken
                if !seed.isExpiredOrExpiringSoon && (!forceRefresh || rotated) { return seed }
                guard !seed.refreshToken.isEmpty else {
                    throw CodexError.refreshFailed("Missing refresh_token")
                }
                func classify(_ error: Error, attempted: CodexAuthData) {
                    if case CodexError.refreshFailed(let message) = error,
                       ["invalid_grant", "token_revoked", "refresh_token_reused", "account_deactivated"].contains(where: { message.lowercased().contains($0) }) {
                        self.recordAuthError(accountId: accountId, error: error.localizedDescription, expectedAccessToken: attempted.accessToken)
                    }
                }
                do {
                    let refreshed = try await Self.refreshOAuthToken(seed)
                    return try self.commitRefresh(refreshed, replacing: seed, accountId: accountId)
                } catch {
                    // Fallback: if Codex Desktop rotated the refresh token concurrently, adopt the newer ~/.codex/auth.json token
                    if let adopted = try self.withStoreLock({
                        try self.adoptNewerExternalTokenLocked(forAccountId: accountId, in: self.loadOrMigrateDatabaseLocked())
                    }),
                       adopted.refreshToken != seed.refreshToken {
                        if !adopted.isExpiredOrExpiringSoon {
                            return adopted
                        }
                        do {
                            let retried = try await Self.refreshOAuthToken(adopted)
                            return try self.commitRefresh(retried, replacing: adopted, accountId: accountId)
                        } catch {
                            classify(error, attempted: adopted)
                            throw error
                        }
                    }
                    classify(error, attempted: seed)
                    throw error
                }
            }
            inFlightRefreshTasks[accountId] = newTask
            return .task(newTask)
        }

        switch resolution {
        case .immediate(let auth):
            return auth
        case .task(let taskToAwait):
            return try await taskToAwait.value
        }
    }

    private func acquireRefreshLock(for accountId: String) async throws -> StoreLock {
        let key = SHA256.hash(data: Data(accountId.utf8)).map { String(format: "%02x", $0) }.joined()
        let url = accountsFileURL.deletingLastPathComponent().appendingPathComponent("codex_refresh_\(key)")
        // Blocking flock must not occupy a cooperative executor thread.
        return try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .utility).async {
                do { continuation.resume(returning: try StoreLock(url)) }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    private func commitRefresh(_ fresh: CodexAuthData, replacing seed: CodexAuthData, accountId: String) throws -> CodexAuthData {
        try withStoreLock {
            var db = loadOrMigrateDatabaseLocked()
            guard let i = db.accounts.firstIndex(where: { $0.id == accountId }),
                  db.accounts[i].auth.accessToken == seed.accessToken,
                  db.accounts[i].auth.refreshToken == seed.refreshToken,
                  db.accounts[i].matchesIdentity(of: fresh) || (seed.accountId == nil && seed.email == nil)
            else { throw CodexError.notAuthenticated }
            db.accounts[i].auth = fresh
            if db.accounts[i].isAuthRevoked { db.accounts[i].lastError = nil }
            try saveDatabaseLocked(db)
            if db.activeAccountId == accountId { try? saveLegacyLocked(fresh) }
            syncBackToCodexCLIIfSameAccount(fresh, replacing: seed)
            return fresh
        }
    }

    private func clearInFlightRefreshTask(for accountId: String) {
        lock.withLock {
            _ = inFlightRefreshTasks.removeValue(forKey: accountId)
        }
    }

    private func adoptNewerExternalTokenLocked(forAccountId accountId: String, in database: CodexAccountsDatabase) throws -> CodexAuthData? {
        var db = database
        guard let idx = db.accounts.firstIndex(where: { $0.id == accountId }) else { return nil }
        let existing = db.accounts[idx]

        let externalCandidates = [
            Self.parseCodexCLIAuthFile(homeDirectory.appendingPathComponent(".codex/auth.json")),
            Self.parseCCPAuthFile(homeDirectory.appendingPathComponent(".config/claude-code-proxy/codex/auth.json"))
        ].compactMap { $0 }.filter { existing.matchesIdentity(of: $0) }

        guard let newest = externalCandidates.max(by: { $0.expiresAt < $1.expiresAt }),
              newest.expiresAt > existing.auth.expiresAt else {
            return nil
        }
        var merged = newest
        if merged.refreshToken.isEmpty { merged.refreshToken = existing.auth.refreshToken }
        if merged.email == nil { merged.email = existing.auth.email }
        if merged.accountId == nil { merged.accountId = existing.auth.accountId }
        db.accounts[idx].auth = merged
        if existing.isAuthRevoked { db.accounts[idx].lastError = nil }
        try saveDatabaseLocked(db)
        return merged
    }

    /// Keeps `~/.codex/auth.json` in sync ONLY when it already belongs to the exact same ChatGPT account,
    /// preventing Codex Desktop from seeing a stale single-use refresh token while never switching its account.
    private func syncBackToCodexCLIIfSameAccount(_ refreshed: CodexAuthData, replacing seed: CodexAuthData) {
        let cliURL = homeDirectory.appendingPathComponent(".codex/auth.json")
        guard let data = try? Self.readRegularFileData(at: cliURL),
              var obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              var tokens = obj["tokens"] as? [String: Any],
              let cliAuth = Self.parseCodexCLIAuthData(data), cliAuth.refreshToken == seed.refreshToken,
              let a = cliAuth.accountId, !a.isEmpty,
              let b = refreshed.accountId, !b.isEmpty,
              a.caseInsensitiveCompare(b) == .orderedSame,
              (refreshed.expiresAt > cliAuth.expiresAt || (!refreshed.refreshToken.isEmpty && refreshed.refreshToken != cliAuth.refreshToken)) else {
            return
        }
        tokens["access_token"] = refreshed.accessToken
        if !refreshed.refreshToken.isEmpty {
            tokens["refresh_token"] = refreshed.refreshToken
        }
        obj["tokens"] = tokens
        if let updated = try? JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys]) {
            try? SystemOps.atomicReplace(path: cliURL.path, data: updated, mode: 0o600)
        }
    }

    // MARK: - OAuth PKCE Exchange & Token Refresh

    public static func exchangeOAuthCode(
        code: String,
        codeVerifier: String,
        redirectURI: String
    ) async throws -> CodexAuthData {
        var comps = URLComponents()
        comps.queryItems = [
            URLQueryItem(name: "grant_type", value: "authorization_code"),
            URLQueryItem(name: "code", value: code),
            URLQueryItem(name: "redirect_uri", value: redirectURI),
            URLQueryItem(name: "client_id", value: clientID),
            URLQueryItem(name: "code_verifier", value: codeVerifier)
        ]
        let formBody = comps.percentEncodedQuery ?? ""
        var req = URLRequest(url: tokenEndpoint)
        req.httpMethod = "POST"
        req.setValue("application/x-www-form-urlencoded", forHTTPHeaderField: "Content-Type")
        req.setValue("application/json", forHTTPHeaderField: "Accept")
        req.httpBody = Data(formBody.utf8)

        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let access = obj["access_token"] as? String, !access.isEmpty else {
            let errText = String(data: data, encoding: .utf8) ?? "HTTP \(status)"
            throw CodexError.refreshFailed(String(errText.prefix(240)))
        }
        let refresh = (obj["refresh_token"] as? String) ?? ""
        let idToken = obj["id_token"] as? String
        let expiresIn = (obj["expires_in"] as? NSNumber)?.int64Value ?? 3600
        let accessMeta = decodeJWTMetadata(access)
        let idMeta = idToken.map { decodeJWTMetadata($0) }
        let expiresAt = accessMeta.exp ?? (Int64(Date().timeIntervalSince1970) + expiresIn)
        return CodexAuthData(
            accessToken: access,
            refreshToken: refresh,
            expiresAt: expiresAt,
            accountId: accessMeta.accountId ?? idMeta?.accountId,
            email: accessMeta.email ?? idMeta?.email
        )
    }

    public static func refreshOAuthToken(_ current: CodexAuthData) async throws -> CodexAuthData {
        let bodyObj: [String: String] = [
            "grant_type": "refresh_token",
            "client_id": clientID,
            "refresh_token": current.refreshToken
        ]
        var req = URLRequest(url: tokenEndpoint)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = try JSONSerialization.data(withJSONObject: bodyObj)

        let (data, resp) = try await session.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status),
              let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let access = obj["access_token"] as? String, !access.isEmpty else {
            let errText = String(data: data, encoding: .utf8) ?? "HTTP \(status)"
            throw CodexError.refreshFailed(String(errText.prefix(220)))
        }
        let newRefresh = (obj["refresh_token"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? current.refreshToken
        let idToken = obj["id_token"] as? String
        let expiresIn = (obj["expires_in"] as? NSNumber)?.int64Value ?? 3600
        let jwtMeta = decodeJWTMetadata(access)
        let idMeta = idToken.map { decodeJWTMetadata($0) }
        let expiresAt = jwtMeta.exp ?? (Int64(Date().timeIntervalSince1970) + expiresIn)
        return CodexAuthData(
            accessToken: access,
            refreshToken: newRefresh,
            expiresAt: expiresAt,
            accountId: jwtMeta.accountId ?? idMeta?.accountId ?? current.accountId,
            email: jwtMeta.email ?? idMeta?.email ?? current.email
        )
    }

    // MARK: - Live Quota Fetching (`chatgpt.com/backend-api/wham/usage`) & Header Parsers

    @discardableResult
    public func fetchUsage(forAccountId accountId: String, preserveCooldown: Bool = false) async throws -> CodexQuotaSnapshot {
        var auth = try await ensureFreshAuth(forAccountId: accountId)
        for attempt in 0..<2 {
            let requestedAt = Int64(Date().timeIntervalSince1970)
            var req = URLRequest(url: Self.usageEndpoint)
            req.httpMethod = "GET"
            req.setValue("Bearer \(auth.accessToken)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            req.setValue("codex_cli_rs/0.177.3 (Mac OS 15.0; arm64)", forHTTPHeaderField: "User-Agent")
            req.setValue("codex_cli_rs", forHTTPHeaderField: "originator")
            if let acct = auth.accountId, !acct.isEmpty {
                req.setValue(acct, forHTTPHeaderField: "chatgpt-account-id")
            }

            let (data, resp) = try await Self.session.data(for: req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if status == 401 && attempt == 0 && !auth.refreshToken.isEmpty {
                auth = try await ensureFreshAuth(forAccountId: accountId, forceRefresh: true, failedAccessToken: auth.accessToken)
                continue
            }
            guard (200..<300).contains(status) else {
                let msg = String(data: data, encoding: .utf8) ?? "HTTP \(status)"
                throw CodexError.httpError(status: status, message: String(msg.prefix(200)))
            }
            guard var parsed = Self.parseWhamUsageJSON(data) else {
                throw CodexError.httpError(status: status, message: "Malformed wham/usage payload")
            }
            // Compute relative resets at receipt, but order concurrent observations by request start.
            parsed.quota.lastUpdated = requestedAt
            updateQuota(accountId: accountId, quota: parsed.quota, preserveCooldown: preserveCooldown)
            // Backfill missing email/accountId from wham/usage response if JWT lacked them
            if (auth.email == nil && parsed.email != nil) || (auth.accountId == nil && parsed.accountId != nil) {
                try? withStoreLock {
                    var db = loadOrMigrateDatabaseLocked()
                    guard let i = db.accounts.firstIndex(where: { $0.id == accountId && $0.auth.accessToken == auth.accessToken }) else { return }
                    if db.accounts[i].auth.email == nil { db.accounts[i].auth.email = parsed.email }
                    if db.accounts[i].auth.accountId == nil { db.accounts[i].auth.accountId = parsed.accountId }
                    try saveDatabaseLocked(db)
                }
            }
            return parsed.quota
        }
        throw CodexError.httpError(status: 401, message: "Unauthorized")
    }

    @discardableResult
    public func refreshAllQuotas() async -> [CodexAccount] {
        let accounts = loadAccounts()
        let now = Int64(Date().timeIntervalSince1970)
        await withTaskGroup(of: Void.self) { group in
            for acc in accounts where !acc.isAuthRevoked && !acc.auth.accessToken.isEmpty {
                let accId = acc.id
                let isEnabled = !acc.disabled
                let needsProactiveKeepAlive = isEnabled
                    && !acc.auth.refreshToken.isEmpty
                    && acc.auth.expiresAt > 0
                    && acc.auth.expiresAt <= now + 3 * 86_400
                group.addTask {
                    if needsProactiveKeepAlive {
                        _ = try? await self.ensureFreshAuth(forAccountId: accId, forceRefresh: true, failedAccessToken: acc.auth.accessToken)
                    }
                    _ = try? await self.fetchUsage(forAccountId: accId)
                    if isEnabled {
                        _ = try? await self.fetchSupportedModels(forAccountId: accId)
                    }
                }
            }
        }
        return loadAccounts()
    }

    @discardableResult
    public func fetchSupportedModels(forAccountId accountId: String) async throws -> [CatalogModel] {
        var auth = try await ensureFreshAuth(forAccountId: accountId)
        for attempt in 0..<2 {
            var req = URLRequest(url: Self.modelsEndpoint)
            req.httpMethod = "GET"
            req.setValue("Bearer \(auth.accessToken)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Accept")
            req.setValue("codex_cli_rs/0.177.3 (Mac OS 15.0; arm64)", forHTTPHeaderField: "User-Agent")
            req.setValue("codex_cli_rs", forHTTPHeaderField: "originator")
            if let acct = auth.accountId, !acct.isEmpty {
                req.setValue(acct, forHTTPHeaderField: "chatgpt-account-id")
            }

            let (data, resp) = try await Self.session.data(for: req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            if status == 401 && attempt == 0 && !auth.refreshToken.isEmpty {
                auth = try await ensureFreshAuth(forAccountId: accountId, forceRefresh: true, failedAccessToken: auth.accessToken)
                continue
            }
            guard (200..<300).contains(status) else {
                let msg = String(data: data, encoding: .utf8) ?? "HTTP \(status)"
                throw CodexError.httpError(status: status, message: String(msg.prefix(200)))
            }
            let parsed = Self.parseCodexModelsJSON(data)
            let supportedSlugs = Self.parseSupportedModelSlugsJSON(data)
            if !supportedSlugs.isEmpty {
                updateSupportedModels(accountId: accountId, modelSlugs: supportedSlugs)
            } else if !parsed.isEmpty {
                updateSupportedModels(accountId: accountId, modelSlugs: parsed.map(\.id))
            }
            return parsed
        }
        return []
    }

    public static func parseWhamUsageJSON(
        _ data: Data,
        now: Int64 = Int64(Date().timeIntervalSince1970)
    ) -> (quota: CodexQuotaSnapshot, email: String?, accountId: String?)? {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else {
            return nil
        }
        let email = (root["email"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let accountId = (root["account_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        let planType = (root["plan_type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let rl = root["rate_limit"] as? [String: Any], !rl.isEmpty else { return nil }
        let allowed = (rl["allowed"] as? Bool) ?? true
        let limitReached = (rl["limit_reached"] as? Bool) ?? false

        func parseWindow(_ obj: [String: Any]?) -> (used: Double?, resetAt: Int64?) {
            guard let obj else { return (nil, nil) }
            let used = (obj["used_percent"] as? NSNumber).map { max(0.0, min(100.0, $0.doubleValue)) }
            let resetAt: Int64?
            if let r = (obj["reset_at"] as? NSNumber)?.int64Value, r > 0 {
                resetAt = r
            } else if let after = (obj["reset_after_seconds"] as? NSNumber)?.int64Value, after > 0 {
                resetAt = resetTimestamp(now: now, after: after)
            } else {
                resetAt = nil
            }
            return (used, resetAt)
        }

        let primary = parseWindow(rl["primary_window"] as? [String: Any])
        let secondary = parseWindow(rl["secondary_window"] as? [String: Any])
        guard primary.used != nil || secondary.used != nil || limitReached || !allowed else { return nil }

        var snap = CodexQuotaSnapshot(
            planType: planType,
            allowed: allowed,
            limitReached: limitReached,
            primaryUsedPercent: primary.used.map { Int($0.rounded()) },
            primaryResetAt: primary.resetAt,
            secondaryUsedPercent: secondary.used.map { Int($0.rounded()) },
            secondaryResetAt: secondary.resetAt,
            lastUpdated: now
        )
        if snap.primaryUsedPercent == 100, primary.used != 100 { snap.primaryRoundedUp = true }
        if snap.secondaryUsedPercent == 100, secondary.used != 100 { snap.secondaryRoundedUp = true }
        return (snap, email, accountId)
    }

    private static func resetTimestamp(now: Int64, after seconds: Int64) -> Int64? {
        guard seconds > 0 else { return nil }
        let (timestamp, overflow) = now.addingReportingOverflow(seconds)
        return overflow ? nil : timestamp
    }

    /// Extracts passive live Codex quota headers (`x-codex-primary-used-percent`, `x-codex-secondary-used-percent`, etc.)
    /// returned by `chatgpt.com/backend-api/codex/responses` without extra network calls.
    public static func parseRateLimitHeaders(
        _ headers: [String: String],
        existing: CodexQuotaSnapshot?,
        now: Int64 = Int64(Date().timeIntervalSince1970)
    ) -> CodexQuotaSnapshot? {
        func parsePercent(_ raw: String?) -> Double? {
            guard let s = raw?.trimmingCharacters(in: .whitespaces), !s.isEmpty,
                  let d = Double(s), d.isFinite else { return nil }
            return max(0.0, min(100.0, d))
        }
        let pUsed = parsePercent(headers["x-codex-primary-used-percent"])
        let sUsed = parsePercent(headers["x-codex-secondary-used-percent"])
        let plan = headers["x-codex-plan-type"]?.trimmingCharacters(in: .whitespacesAndNewlines)
        guard pUsed != nil || sUsed != nil || (plan?.isEmpty == false) else { return nil }

        func parseReset(_ window: String) -> Int64? {
            let prefix = "x-codex-\(window)-reset-"
            if let raw = headers[prefix + "at"], let at = Int64(raw.trimmingCharacters(in: .whitespaces)), at > 0 { return at }
            guard let raw = headers[prefix + "after-seconds"],
                  let secs = Int64(raw.trimmingCharacters(in: .whitespaces)) else { return nil }
            return resetTimestamp(now: now, after: secs)
        }
        let headerPReset = parseReset("primary")
        let headerSReset = parseReset("secondary")

        let existingPrimaryAlive = existing.map { ($0.primaryResetAt ?? 0) > now } ?? false
        let existingSecondaryAlive = existing.map { ($0.secondaryResetAt ?? 0) > now } ?? false

        let pReset = headerPReset ?? (existingPrimaryAlive ? existing?.primaryResetAt : nil)
        let sReset = headerSReset ?? (existingSecondaryAlive ? existing?.secondaryResetAt : nil)

        // Never inherit a stale/expired 100% used_percent onto a newly reset window.
        let effPrimary = pUsed.map { Int($0.rounded()) } ?? ((headerPReset == nil && existingPrimaryAlive) ? existing?.primaryUsedPercent : nil)
        let effSecondary = sUsed.map { Int($0.rounded()) } ?? ((headerSReset == nil && existingSecondaryAlive) ? existing?.secondaryUsedPercent : nil)
        let roundedP = effPrimary == 100 && (pUsed.map { $0 < 100 } ?? (existing?.primaryRoundedUp == true))
        let roundedS = effSecondary == 100 && (sUsed.map { $0 < 100 } ?? (existing?.secondaryRoundedUp == true))
        let exhausted = (effPrimary == 100 && !roundedP) || (effSecondary == 100 && !roundedS)
        var snapshot = CodexQuotaSnapshot(
            planType: (plan?.isEmpty == false ? plan : nil) ?? existing?.planType,
            allowed: !exhausted,
            limitReached: exhausted,
            primaryUsedPercent: effPrimary,
            primaryResetAt: pReset,
            secondaryUsedPercent: effSecondary,
            secondaryResetAt: sReset,
            lastUpdated: now
        )
        if pUsed == nil, effPrimary != nil { snapshot.primaryObservedAt = existing?.primaryObservedAt ?? existing?.lastUpdated }
        if sUsed == nil, effSecondary != nil { snapshot.secondaryObservedAt = existing?.secondaryObservedAt ?? existing?.lastUpdated }
        if roundedP { snapshot.primaryRoundedUp = true }
        if roundedS { snapshot.secondaryRoundedUp = true }
        return snapshot
    }

    private static func unwrapCodexErrorObject(_ root: [String: Any]) -> [String: Any] {
        (root["error"] as? [String: Any])
            ?? (root["detail"] as? [String: Any])
            ?? root
    }

    private static let usageLimitCodes = ["usage_limit_reached", "usage_limit_exceeded", "insufficient_quota", "quota_exceeded"]

    /// Status, Retry-After and reset headers alone also occur on WAF and burst throttles.
    public static func isUsageLimit(status: Int, body: Data, headers: [String: String]) -> Bool {
        guard [402, 403, 429].contains(status),
              !(headers["content-type"] ?? "").lowercased().contains("html"),
              String(decoding: body.prefix(128), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).first != "<"
        else { return false }
        if let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any] {
            let error = unwrapCodexErrorObject(root)
            for key in ["code", "type"] {
                if let code = error[key] as? String,
                   usageLimitCodes.contains(code.lowercased()) {
                    return true
                }
            }
        }
        // Never infer a permission error's cause from incidental quota telemetry.
        return status == 429 && parseRateLimitHeaders(headers, existing: nil)?.limitReached == true
    }

    fileprivate static let permanentCodes: Set<String> = [
        "account_deactivated", "deactivated_workspace", "token_revoked",
        "account_suspended", "invalid_token", "user_deactivated"
    ]

    /// Detects permanent JSON account/auth revocation errors on HTTP 403 (never HTML/WAF challenges).
    public static func isPermanentAccountError(status: Int, body: Data, headers: [String: String]) -> Bool {
        guard status == 403,
              !(headers["content-type"] ?? "").lowercased().contains("html"),
              String(decoding: body.prefix(128), as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines).first != "<",
              let root = try? JSONSerialization.jsonObject(with: body) as? [String: Any] else {
            return false
        }
        let error = unwrapCodexErrorObject(root)
        for key in ["code", "type"] {
            if let code = (error[key] as? String)?.lowercased(), permanentCodes.contains(code) {
                return true
            }
        }
        if let detailStr = (root["detail"] as? String)?.lowercased(),
           permanentCodes.contains(where: { detailStr.contains($0) }) {
            return true
        }
        return false
    }

    /// Parses OpenAI/ChatGPT 429 error JSON (`error.resets_at`, `detail.resets_at`, `Retry-After`, or `x-codex-*` headers)
    /// into a Unix timestamp for automatic cooldown & rotation.
    public static func parseRateLimitErrorResetAt(
        body: Data,
        headers: [String: String],
        now: Int64 = Int64(Date().timeIntervalSince1970)
    ) -> Int64? {
        if let obj = (try? JSONSerialization.jsonObject(with: body)) as? [String: Any] {
            let errObj = unwrapCodexErrorObject(obj)
            if let r = (errObj["resets_at"] as? NSNumber)?.int64Value, r > now {
                return r
            }
            if let sec = (errObj["resets_in_seconds"] as? NSNumber)?.int64Value,
               let reset = resetTimestamp(now: now, after: sec) { return reset }
        }
        if let ra = headers["retry-after"].flatMap({ Int64($0.trimmingCharacters(in: .whitespaces)) }),
           let reset = resetTimestamp(now: now, after: ra) { return reset }
        if let pReset = headers["x-codex-primary-reset-at"].flatMap({ Int64($0.trimmingCharacters(in: .whitespaces)) }), pReset > now {
            return pReset
        }
        if let pAfter = headers["x-codex-primary-reset-after-seconds"].flatMap({ Int64($0.trimmingCharacters(in: .whitespaces)) }), pAfter > 0 {
            return resetTimestamp(now: now, after: pAfter)
        }
        return nil
    }

    // MARK: - File Parsers (unit-tested)

    public static func parseCCPAuthFile(_ url: URL) -> CodexAuthData? {
        guard let data = try? readRegularFileData(at: url) else { return nil }
        return parseCCPAuthData(data)
    }

    public static func parseCCPAuthData(_ data: Data) -> CodexAuthData? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let access = obj["access"] as? String, !access.isEmpty else {
            return nil
        }
        let refresh = (obj["refresh"] as? String) ?? ""
        let rawExp = (obj["expires"] as? NSNumber)?.int64Value ?? 0
        // CCP stores expires in ms (> 1e12) or seconds
        let expSec = rawExp > 1_000_000_000_000 ? rawExp / 1000 : rawExp
        let jwt = decodeJWTMetadata(access)
        let effectiveExp = expSec > 0 ? expSec : (jwt.exp ?? 0)
        return CodexAuthData(
            accessToken: access,
            refreshToken: refresh,
            expiresAt: effectiveExp,
            accountId: (obj["accountId"] as? String) ?? jwt.accountId,
            email: jwt.email
        )
    }

    public static func parseCodexCLIAuthFile(_ url: URL) -> CodexAuthData? {
        guard let data = try? readRegularFileData(at: url) else { return nil }
        return parseCodexCLIAuthData(data)
    }

    public static func parseCodexCLIAuthData(_ data: Data) -> CodexAuthData? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = obj["tokens"] as? [String: Any],
              let access = tokens["access_token"] as? String, !access.isEmpty else {
            return nil
        }
        let refresh = (tokens["refresh_token"] as? String) ?? ""
        let idToken = tokens["id_token"] as? String
        let jwt = decodeJWTMetadata(access)
        let idJwt = idToken.map { decodeJWTMetadata($0) }
        return CodexAuthData(
            accessToken: access,
            refreshToken: refresh,
            expiresAt: jwt.exp ?? 0,
            accountId: (tokens["account_id"] as? String) ?? jwt.accountId ?? idJwt?.accountId,
            email: jwt.email ?? idJwt?.email
        )
    }

    public static func decodeJWTMetadata(_ token: String) -> (exp: Int64?, email: String?, accountId: String?) {
        let parts = token.split(separator: ".")
        guard parts.count >= 2 else { return (nil, nil, nil) }
        var b64 = String(parts[1])
            .replacingOccurrences(of: "-", with: "+")
            .replacingOccurrences(of: "_", with: "/")
        let rem = b64.count % 4
        if rem > 0 { b64 += String(repeating: "=", count: 4 - rem) }
        guard let data = Data(base64Encoded: b64),
              let claims = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return (nil, nil, nil)
        }
        let exp = (claims["exp"] as? NSNumber)?.int64Value
        let profile = claims["https://api.openai.com/profile"] as? [String: Any]
        let email = (profile?["email"] as? String) ?? (claims["email"] as? String)
        let authClaim = claims["https://api.openai.com/auth"] as? [String: Any]
        let accountId = authClaim?["chatgpt_account_id"] as? String
        return (exp, email, accountId)
    }

    public struct WarmUpResult: Equatable, Sendable {
        public let accountId: String
        public let email: String
        public let model: String
        public let success: Bool
        public let statusCode: Int
        public let error: String?
    }

    /// Selects a lightweight warm-up model for starting the 5h window without spending Astra quota:
    /// - Paid (Plus/Pro/Team) accounts: latest Sol (`gpt-6.2-sol` -> `gpt-6.1-sol` -> `gpt-6-sol` -> any `*sol*`).
    /// - Free accounts (or when Sol is unavailable): lightest Luna (`gpt-6-luna` -> `gpt-5.6-luna`).
    public static func warmUpModel(for account: CodexAccount) -> String {
        let supported = (account.supportedModels ?? []).map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }.filter { !$0.isEmpty }
        let isFree = account.normalizedPlan == "FREE"

        if !isFree {
            for preferred in ["gpt-6.2-sol", "gpt-6.1-sol", "gpt-6-sol"] {
                if let match = supported.first(where: { $0.caseInsensitiveCompare(preferred) == .orderedSame }) {
                    return match
                }
            }
            if let anySol = supported.first(where: { $0.lowercased().contains("sol") }) {
                return anySol
            }
            if supported.isEmpty {
                return "gpt-6.2-sol"
            }
        }

        for light in ["gpt-6-luna", "gpt-5.6-luna"] {
            if let match = supported.first(where: { $0.caseInsensitiveCompare(light) == .orderedSame }) {
                return match
            }
        }
        if let anyLuna = supported.first(where: { $0.lowercased().contains("luna") || $0.lowercased().contains("mini") }) {
            return anyLuna
        }
        return supported.first ?? (isFree ? "gpt-6-luna" : "gpt-6.2-sol")
    }

    /// Sends a minimal `low`-effort warm-up ping using a lightweight model (latest Sol on paid plans, Luna on Free)
    /// to trigger the 5h reset timer early, then refreshes `wham/usage` immediately.
    @discardableResult
    public func warmUpAccount(forAccountId accountId: String) async -> WarmUpResult {
        guard let account = loadAccounts().first(where: { $0.id == accountId }) else {
            return WarmUpResult(accountId: accountId, email: accountId, model: "gpt-6.2-sol", success: false, statusCode: 404, error: "Account not found")
        }
        let model = Self.warmUpModel(for: account)
        var auth: CodexAuthData
        do {
            auth = try await ensureFreshAuth(forAccountId: accountId)
        } catch {
            return WarmUpResult(accountId: accountId, email: account.displayEmail, model: model, success: false, statusCode: 401, error: error.localizedDescription)
        }

        let payload: [String: Any] = [
            "model": model,
            "instructions": "Reply with OK.",
            "input": [[
                "role": "user",
                "content": [["type": "input_text", "text": "ping"]]
            ]],
            "reasoning": ["effort": "low"],
            "store": false,
            "stream": true
        ]
        guard let bodyData = try? JSONSerialization.data(withJSONObject: payload) else {
            return WarmUpResult(accountId: accountId, email: account.displayEmail, model: model, success: false, statusCode: 500, error: "Failed to encode payload")
        }

        for attempt in 0..<2 {
            var req = URLRequest(url: Self.responsesEndpoint)
            req.httpMethod = "POST"
            req.setValue("Bearer \(auth.accessToken)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            req.setValue("codex_cli_rs/0.177.3 (Mac OS 15.0; arm64)", forHTTPHeaderField: "User-Agent")
            req.setValue("codex_cli_rs", forHTTPHeaderField: "originator")
            if let acct = auth.accountId, !acct.isEmpty {
                req.setValue(acct, forHTTPHeaderField: "chatgpt-account-id")
            }
            req.httpBody = bodyData

            do {
                let (data, resp) = try await Self.session.data(for: req)
                let httpResp = resp as? HTTPURLResponse
                let status = httpResp?.statusCode ?? 0
                var headers: [String: String] = [:]
                if let raw = httpResp?.allHeaderFields {
                    for (k, v) in raw {
                        headers[String(describing: k).lowercased()] = String(describing: v)
                    }
                }
                let headerQuota = Self.parseRateLimitHeaders(headers, existing: nil)

                if status == 401 && attempt == 0 && !auth.refreshToken.isEmpty {
                    auth = try await ensureFreshAuth(forAccountId: accountId, forceRefresh: true, failedAccessToken: auth.accessToken)
                    continue
                }
                if (200..<300).contains(status) {
                    let agg = CodexTranslators.CodexResponseAggregator()
                    var parser = LocalProxyServer.SSEParser()
                    var cursor = data.startIndex
                    while let event = try parser.next(in: data, cursor: &cursor) ?? parser.finish() {
                        if event == Data("[DONE]".utf8) { break }
                        guard let root = try? JSONSerialization.jsonObject(with: event) as? [String: Any],
                              root["type"] is String else { throw URLError(.cannotParseResponse) }
                        agg.processEvent(event)
                        if agg.sawTerminal { break }
                        if let message = agg.failedErrorMessage {
                            let code = agg.failedErrorCode?.lowercased() ?? ""
                            if Self.usageLimitCodes.contains(code) || Self.usageLimitCodes.contains(where: { message.lowercased().contains($0) }) {
                                let reset = Self.parseRateLimitErrorResetAt(body: agg.failureBody ?? event, headers: headers)
                                recordRateLimit(accountId: accountId, resetAt: reset, error: message, quotaUpdate: headerQuota)
                            }
                            return WarmUpResult(accountId: accountId, email: account.displayEmail, model: model, success: false, statusCode: status, error: message)
                        }
                    }
                    guard agg.sawTerminal else {
                        return WarmUpResult(accountId: accountId, email: account.displayEmail, model: model, success: false,
                                            statusCode: status, error: "Codex warm-up ended without a terminal event")
                    }
                    if let headerQuota {
                        updateQuota(accountId: accountId, quota: headerQuota)
                    }
                    _ = try? await fetchUsage(forAccountId: accountId)
                    return WarmUpResult(accountId: accountId, email: account.displayEmail, model: model, success: true, statusCode: status, error: nil)
                }
                let errText = String(data: data, encoding: .utf8) ?? "HTTP \(status)"
                if Self.isUsageLimit(status: status, body: data, headers: headers) {
                    let resetAt = Self.parseRateLimitErrorResetAt(body: data, headers: headers)
                    recordRateLimit(accountId: accountId, resetAt: resetAt, error: errText, quotaUpdate: headerQuota)
                    _ = try? await fetchUsage(forAccountId: accountId, preserveCooldown: true)
                }
                return WarmUpResult(accountId: accountId, email: account.displayEmail, model: model, success: false, statusCode: status, error: String(errText.prefix(160)))
            } catch {
                return WarmUpResult(accountId: accountId, email: account.displayEmail, model: model, success: false, statusCode: 0, error: error.localizedDescription)
            }
        }
        return WarmUpResult(accountId: accountId, email: account.displayEmail, model: model, success: false, statusCode: 401, error: "Unauthorized")
    }

    // MARK: - Portable Export & Universal Import (compatible with `~/.codex/auth.json` and Open AGManager)

    /// Exports a single Codex account in `~/.codex/auth.json`-compatible JSON format (OAuth tokens only — never passwords/2FA).
    public static func exportSingleAccountJSON(_ account: CodexAccount) throws -> Data {
        var tokens: [String: Any] = [
            "access_token": account.auth.accessToken,
            "refresh_token": account.auth.refreshToken
        ]
        if let acctId = account.auth.accountId, !acctId.isEmpty {
            tokens["account_id"] = acctId
        }
        var root: [String: Any] = [
            "openag_codex_export": 1,
            "auth_mode": "chatgpt",
            "tokens": tokens
        ]
        if let email = account.auth.email, !email.isEmpty {
            root["email"] = email
        }
        if let plan = account.quota?.planType, !plan.isEmpty {
            root["plan_type"] = plan
        }
        if account.auth.expiresAt > 0 {
            root["expires_at"] = account.auth.expiresAt
        }
        return try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
    }

    /// Exports all saved Codex accounts into a portable JSON bundle (`0600`, OAuth tokens only — never vault passwords/2FA).
    public func exportAllAccountsJSON() throws -> Data {
        let accounts = loadAccounts()
        guard !accounts.isEmpty else { throw CodexError.notAuthenticated }
        let items: [[String: Any]] = accounts.map { acc in
            var tokens: [String: Any] = [
                "access_token": acc.auth.accessToken,
                "refresh_token": acc.auth.refreshToken
            ]
            if let acctId = acc.auth.accountId, !acctId.isEmpty {
                tokens["account_id"] = acctId
            }
            var item: [String: Any] = [
                "auth_mode": "chatgpt",
                "tokens": tokens
            ]
            if let email = acc.auth.email, !email.isEmpty {
                item["email"] = email
            }
            if let plan = acc.quota?.planType, !plan.isEmpty {
                item["plan_type"] = plan
            }
            if acc.auth.expiresAt > 0 {
                item["expires_at"] = acc.auth.expiresAt
            }
            return item
        }
        let root: [String: Any] = [
            "openag_codex_export": 1,
            "exported_at": ISO8601DateFormatter().string(from: Date()),
            "accounts": items
        ]
        return try JSONSerialization.data(withJSONObject: root, options: [.prettyPrinted, .sortedKeys])
    }

    /// Parses portable Codex account JSON in any supported format:
    /// 1) Open AGManager single/batch export (`openag_codex_export`),
    /// 2) `~/.codex/auth.json` (`{"tokens": {"access_token": ..., "refresh_token": ...}}`),
    /// 3) `codex_accounts.json` (`{"accounts": [{"auth": ...}]}`),
    /// 4) Legacy `codex_auth.json` (`{"accessToken": ..., "refreshToken": ...}`),
    /// 5) CCP `auth.json` (`{"access": ..., "refresh": ...}`).
    public static func parseImportedAccountsJSON(_ data: Data) -> [CodexAuthData] {
        // 1. Try direct CodexAccountsDatabase decode
        if let db = try? JSONDecoder().decode(CodexAccountsDatabase.self, from: data), !db.accounts.isEmpty {
            return db.accounts.map(\.auth).filter { !$0.accessToken.isEmpty }
        }
        // 2. Try single CodexAuthData decode
        if let single = try? JSONDecoder().decode(CodexAuthData.self, from: data), !single.accessToken.isEmpty {
            return [single]
        }
        // 3. Try single ~/.codex/auth.json or single export dict
        if var enriched = parseCodexCLIAuthData(data) {
            if let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] {
                if enriched.email == nil, let em = obj["email"] as? String, !em.isEmpty { enriched.email = em }
                if enriched.expiresAt <= 0, let exp = (obj["expires_at"] as? NSNumber)?.int64Value { enriched.expiresAt = exp }
            }
            return [enriched]
        }
        // 4. Try single CCP auth.json
        if let ccp = parseCCPAuthData(data) {
            return [ccp]
        }
        // 5. Try batch object `{"accounts": [...]}` or top-level JSON array
        guard let raw = try? JSONSerialization.jsonObject(with: data) else { return [] }
        let entries: [[String: Any]]
        if let arr = raw as? [[String: Any]] {
            entries = arr
        } else if let obj = raw as? [String: Any], let arr = obj["accounts"] as? [[String: Any]] {
            entries = arr
        } else {
            return []
        }

        var results: [CodexAuthData] = []
        for entry in entries {
            guard let itemData = try? JSONSerialization.data(withJSONObject: entry) else { continue }
            if let authObj = entry["auth"] as? [String: Any],
               let authData = try? JSONSerialization.data(withJSONObject: authObj),
               let decoded = try? JSONDecoder().decode(CodexAuthData.self, from: authData),
               !decoded.accessToken.isEmpty {
                results.append(decoded)
            } else if var cli = parseCodexCLIAuthData(itemData) {
                if cli.email == nil, let em = entry["email"] as? String, !em.isEmpty { cli.email = em }
                if cli.expiresAt <= 0, let exp = (entry["expires_at"] as? NSNumber)?.int64Value { cli.expiresAt = exp }
                results.append(cli)
            } else if let ccp = parseCCPAuthData(itemData) {
                results.append(ccp)
            } else if let direct = try? JSONDecoder().decode(CodexAuthData.self, from: itemData), !direct.accessToken.isEmpty {
                results.append(direct)
            }
        }
        return results
    }

    @discardableResult
    public func importAccounts(from data: Data) throws -> [CodexAccount] {
        let parsed = Self.parseImportedAccountsJSON(data)
        guard !parsed.isEmpty else {
            throw CodexError.refreshFailed("No valid Codex account tokens found in JSON")
        }
        let root = try? JSONSerialization.jsonObject(with: data)
        let object = root as? [String: Any]
        let entries = root as? [[String: Any]] ?? object?["accounts"] as? [[String: Any]] ?? (object.map { [$0] } ?? [])
        var plans: [String: String] = [:]
        for entry in entries {
            guard let plan = entry["plan_type"] as? String, !plan.isEmpty,
                  let tokens = entry["tokens"] as? [String: Any], let access = tokens["access_token"] as? String else { continue }
            plans[access] = plan
        }
        return try withStoreLock { try importAccountsLocked(parsed, plans: plans) }
    }

    private func importAccountsLocked(_ parsed: [CodexAuthData], plans: [String: String]) throws -> [CodexAccount] {
        var db = loadOrMigrateDatabaseLocked()
        var ids = Set<String>()
        for auth in parsed {
            let acc = upsertLocked(auth: auth, quota: nil, makeActive: false, into: &db)
            if let plan = plans[auth.accessToken], let i = db.accounts.firstIndex(where: { $0.id == acc.id }),
               db.accounts[i].quota?.planType == nil {
                var q = db.accounts[i].quota ?? CodexQuotaSnapshot(lastUpdated: 0)
                q.planType = plan
                db.accounts[i].quota = q
            }
            ids.insert(acc.id)
        }
        try saveDatabaseLocked(db)
        if let active = db.accounts.first(where: { $0.id == db.activeAccountId }) { try? saveLegacyLocked(active.auth) }
        return db.accounts.filter { ids.contains($0.id) }
    }

    // MARK: - Persistence Internals (called under `withStoreLock`)

    private static func readRegularFileData(at url: URL) throws -> Data {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { throw CocoaError(.fileReadNoSuchFile) }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw POSIXError(.EINVAL) }
        return try Data(contentsOf: url)
    }

    private var backupAccountsFileURL: URL {
        accountsFileURL.deletingPathExtension().appendingPathExtension("backup.json")
    }

    // Provenance of this transaction's read; accessed only under withStoreLock.
    private var loadedPrimary = false

    private func loadOrMigrateDatabaseLocked() -> CodexAccountsDatabase {
        loadedPrimary = false
        if let data = try? Self.readRegularFileData(at: accountsFileURL),
           var db = try? JSONDecoder().decode(CodexAccountsDatabase.self, from: data) {
            loadedPrimary = true
            if db.activeAccountId == nil || !db.accounts.contains(where: { $0.id == db.activeAccountId }) {
                db.activeAccountId = db.accounts.first(where: { !$0.disabled })?.id ?? db.accounts.first?.id
            }
            return db
        }
        // Fallback to rolling backup if primary file was ever truncated/corrupted
        if let data = try? Self.readRegularFileData(at: backupAccountsFileURL),
           var db = try? JSONDecoder().decode(CodexAccountsDatabase.self, from: data) {
            if db.activeAccountId == nil || !db.accounts.contains(where: { $0.id == db.activeAccountId }) {
                db.activeAccountId = db.accounts.first(where: { !$0.disabled })?.id ?? db.accounts.first?.id
            }
            return db
        }

        // Unreadable/corrupt pool files are not a first launch. Do not silently reseed them.
        guard !FileManager.default.fileExists(atPath: accountsFileURL.path),
              !FileManager.default.fileExists(atPath: backupAccountsFileURL.path) else { return CodexAccountsDatabase() }
        // First-time migration from legacy single-account `codex_auth.json`, CCP, and `~/.codex/auth.json`
        var db = CodexAccountsDatabase()
        var seeds: [CodexAuthData] = []
        if let legacy = readLegacyFileLocked() {
            seeds.append(legacy)
        }
        if let ccp = Self.parseCCPAuthFile(homeDirectory.appendingPathComponent(".config/claude-code-proxy/codex/auth.json")) {
            seeds.append(ccp)
        }
        if let cli = Self.parseCodexCLIAuthFile(homeDirectory.appendingPathComponent(".codex/auth.json")) {
            seeds.append(cli)
        }
        for seed in seeds {
            _ = upsertLocked(auth: seed, quota: nil, makeActive: db.accounts.isEmpty, into: &db)
        }
        if !db.accounts.isEmpty {
            try? saveDatabaseLocked(db)
        }
        return db
    }

    @discardableResult
    private func upsertLocked(
        auth: CodexAuthData,
        quota: CodexQuotaSnapshot?,
        makeActive: Bool,
        into db: inout CodexAccountsDatabase
    ) -> CodexAccount {
        if let idx = db.accounts.firstIndex(where: { $0.matchesIdentity(of: auth) }) {
            var existing = db.accounts[idx]
            if auth.expiresAt >= existing.auth.expiresAt {
                var merged = auth
                if merged.refreshToken.isEmpty { merged.refreshToken = existing.auth.refreshToken }
                if merged.email == nil { merged.email = existing.auth.email }
                if merged.accountId == nil { merged.accountId = existing.auth.accountId }
                if existing.isAuthRevoked && merged.accessToken != existing.auth.accessToken {
                    existing.lastError = nil
                }
                existing.auth = merged
            } else {
                if existing.auth.refreshToken.isEmpty && !auth.refreshToken.isEmpty {
                    existing.auth.refreshToken = auth.refreshToken
                }
                if existing.auth.email == nil { existing.auth.email = auth.email }
                if existing.auth.accountId == nil { existing.auth.accountId = auth.accountId }
            }
            if let q = quota {
                existing.quota = q
            }
            db.accounts[idx] = existing
            if makeActive || db.activeAccountId == nil {
                db.activeAccountId = existing.id
            }
            return existing
        }

        let created = CodexAccount(auth: auth, quota: quota)
        db.accounts.append(created)
        if makeActive || db.activeAccountId == nil {
            db.activeAccountId = created.id
        }
        return created
    }

    private func readLegacyFileLocked() -> CodexAuthData? {
        guard let data = try? Self.readRegularFileData(at: fileURL),
              let auth = try? JSONDecoder().decode(CodexAuthData.self, from: data),
              !auth.accessToken.isEmpty else {
            return nil
        }
        return auth
    }

    private var legacyAliasesPool: Bool {
        let path = fileURL.resolvingSymlinksInPath().standardizedFileURL.path
        return [accountsFileURL, backupAccountsFileURL].contains {
            $0.resolvingSymlinksInPath().standardizedFileURL.path.caseInsensitiveCompare(path) == .orderedSame
        }
    }

    private func saveLegacyLocked(_ auth: CodexAuthData) throws {
        guard !legacyAliasesPool else { return }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(auth)
        try SystemOps.atomicReplace(path: fileURL.path, data: data, mode: 0o600)
    }

    private func saveDatabaseLocked(_ db: CodexAccountsDatabase, rotateBackup: Bool = true) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(db)
        // A healthy primary was already decoded under this same flock. On recovery, never
        // replace an unreadable primary or seed over two corrupt copies.
        let healing = !loadedPrimary
        if healing {
            let existing: Data?
            do { existing = try Self.readRegularFileData(at: accountsFileURL) }
            catch CocoaError.fileReadNoSuchFile { existing = nil }
            if existing != nil || FileManager.default.fileExists(atPath: backupAccountsFileURL.path) {
                _ = try JSONDecoder().decode(CodexAccountsDatabase.self, from: Self.readRegularFileData(at: backupAccountsFileURL))
            }
        }
        try SystemOps.atomicReplace(path: accountsFileURL.path, data: data, mode: 0o600)
        loadedPrimary = true
        // Mirror committed credentials/membership, including removals and recovery. Only
        // routine telemetry may lag. A fresh pre-mutation backup could resurrect a removed login.
        if !rotateBackup && !healing,
           let attrs = try? FileManager.default.attributesOfItem(atPath: backupAccountsFileURL.path),
           let mtime = attrs[.modificationDate] as? Date, (0..<60).contains(Date().timeIntervalSince(mtime)),
           attrs[.type] as? FileAttributeType == .typeRegular {
            return
        }
        // The primary is already committed. A failed secondary write must not report a
        // failed OAuth rotation or prevent the legacy mirror from receiving the new token.
        try? SystemOps.atomicReplace(path: backupAccountsFileURL.path, data: data, mode: 0o600)
    }

    // MARK: - Live & Cached Codex Model Catalog

    /// Reads the newest Codex model list from our saved `codex_models.json` or Codex CLI's `~/.codex/models_cache.json`.
    public func loadCachedModels() -> [CatalogModel] {
        let ownURL = modelsFileURL
        let codexCacheURL = homeDirectory.appendingPathComponent(".codex/models_cache.json")
        let candidates = [ownURL, codexCacheURL].sorted { a, b in
            let ma = ((try? FileManager.default.attributesOfItem(atPath: a.path))?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            let mb = ((try? FileManager.default.attributesOfItem(atPath: b.path))?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            return ma > mb
        }
        for url in candidates {
            if let data = try? Data(contentsOf: url) {
                let parsed = Self.parseCodexModelsJSON(data)
                if !parsed.isEmpty { return parsed }
            }
        }
        return []
    }

    /// Queries `chatgpt.com/backend-api/codex/models` using the highest-tier available Codex account
    /// (even if in 5h responses cooldown, so a Free account never overwrites the paid catalog) and persists the response.
    public func fetchAvailableModels() async throws -> [CatalogModel] {
        try await fetchAvailableModels(endpoint: Self.modelsEndpoint)
    }

    func fetchAvailableModels(endpoint: URL) async throws -> [CatalogModel] {
        let generation = UUID()
        let all = try withStoreLock {
            catalogGeneration = generation
            return loadOrMigrateDatabaseLocked().accounts.filter { !$0.disabled && !$0.isAuthRevoked && !$0.auth.accessToken.isEmpty }
        }
        let now = Int64(Date().timeIntervalSince1970)
        let pool = all.sorted { a, b in
            if a.tierScore != b.tierScore { return a.tierScore > b.tierScore }
            if a.isHealthyForUse(now: now) != b.isHealthyForUse(now: now) { return a.isHealthyForUse(now: now) }
            return a.displayEmail.localizedCaseInsensitiveCompare(b.displayEmail) == .orderedAscending
        }
        guard !pool.isEmpty else { throw CodexError.notAuthenticated }

        let hasNonDisabledPaid = all.contains { $0.tierScore >= 1000 }
        var lastError: Error = CodexError.notAuthenticated
        for account in pool {
            do {
                var auth = try await ensureFreshAuth(forAccountId: account.id)
                for attempt in 0..<2 {
                    var req = URLRequest(url: endpoint)
                    req.httpMethod = "GET"
                    req.setValue("Bearer \(auth.accessToken)", forHTTPHeaderField: "Authorization")
                    req.setValue("application/json", forHTTPHeaderField: "Accept")
                    req.setValue("codex_cli_rs/0.177.3 (Mac OS 15.0; arm64)", forHTTPHeaderField: "User-Agent")
                    req.setValue("codex_cli_rs", forHTTPHeaderField: "originator")
                    if let acct = auth.accountId, !acct.isEmpty {
                        req.setValue(acct, forHTTPHeaderField: "chatgpt-account-id")
                    }

                    let (data, resp) = try await Self.session.data(for: req)
                    let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                    if status == 401 && attempt == 0 && !auth.refreshToken.isEmpty {
                        auth = try await ensureFreshAuth(forAccountId: account.id, forceRefresh: true, failedAccessToken: auth.accessToken)
                        continue
                    }
                    guard (200..<300).contains(status) else {
                        let msg = String(data: data, encoding: .utf8) ?? "HTTP \(status)"
                        throw CodexError.httpError(status: status, message: String(msg.prefix(200)))
                    }
                    let parsed = Self.parseCodexModelsJSON(data)
                    let supportedSlugs = Self.parseSupportedModelSlugsJSON(data)
                    try withStoreLock {
                        try Task.checkCancellation()
                        guard catalogGeneration == generation else { throw CancellationError() }
                        let db = loadOrMigrateDatabaseLocked()
                        let live = db.accounts.filter { !$0.disabled && !$0.isAuthRevoked && !$0.auth.accessToken.isEmpty }
                        guard live.map(\.id) == all.map(\.id), live.map(\.tierScore) == all.map(\.tierScore),
                              live.contains(where: { $0.id == account.id && $0.auth.accessToken == auth.accessToken }) else { throw CancellationError() }
                        try? updateSupportedModelsLocked(accountId: account.id,
                            modelSlugs: supportedSlugs.isEmpty ? parsed.map(\.id) : supportedSlugs, database: db)
                        if !parsed.isEmpty && (!hasNonDisabledPaid || account.tierScore >= 1000) {
                            try? SystemOps.atomicReplace(path: modelsFileURL.path, data: data, mode: 0o600)
                        }
                    }
                    // Never allow a Free-tier account fallback to downgrade/overwrite codex_models.json
                    // while any non-disabled paid Plus/Pro/Team account exists in the pool.
                    if hasNonDisabledPaid && account.tierScore < 1000 {
                        let cached = loadCachedModels()
                        if !cached.isEmpty { return cached }
                        break
                    }
                    return parsed
                }
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                lastError = error
                continue
            }
        }
        throw lastError
    }

    /// Collects every model slug with `supported_in_api != false` regardless of UI `visibility`
    /// so valid hidden/legacy API models (e.g. `gpt-5.3-codex`, `gpt-6-luna`) are never blocked by `supportsModel`.
    public static func parseSupportedModelSlugsJSON(_ data: Data) -> [String] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let rawModels = root["models"] as? [[String: Any]] else {
            return []
        }
        var slugs: [String] = []
        var seen = Set<String>()
        for item in rawModels {
            guard let slug = (item["slug"] as? String ?? item["id"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !slug.isEmpty else { continue }
            if let supportedInAPI = item["supported_in_api"] as? Bool, !supportedInAPI {
                continue
            }
            let key = slug.lowercased()
            if seen.insert(key).inserted {
                slugs.append(slug)
            }
        }
        return slugs
    }

    public static func normalizeCodexDisplayName(_ rawName: String?, slug: String) -> String {
        let base = (rawName?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? slug
        // Convert "GPT-6.3-Astra" / "GPT-5.3-Codex" -> "GPT 6.3 Astra" / "GPT 5.3 Codex" for clean selector parity
        let spaced = base.replacingOccurrences(of: "-", with: " ")
        let words = spaced.split(whereSeparator: \.isWhitespace).map { token -> String in
            let s = String(token)
            let lower = s.lowercased()
            if lower == "gpt" { return "GPT" }
            if lower.first?.isLetter == true && lower == s {
                return lower.prefix(1).uppercased() + lower.dropFirst()
            }
            return s
        }
        let joined = words.joined(separator: " ")
        return joined.isEmpty ? base : joined
    }

    public static func parseCodexModelsJSON(_ data: Data) -> [CatalogModel] {
        guard let root = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
              let rawModels = root["models"] as? [[String: Any]] else {
            return []
        }

        struct Entry {
            let priority: Int
            let index: Int
            let model: CatalogModel
        }

        var entries: [Entry] = []
        var seen = Set<String>()

        for (idx, item) in rawModels.enumerated() {
            guard let slug = (item["slug"] as? String ?? item["id"] as? String)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
                !slug.isEmpty else { continue }
            let key = slug.lowercased()
            guard !seen.contains(key) else { continue }

            if let supportedInAPI = item["supported_in_api"] as? Bool, !supportedInAPI {
                continue
            }
            let visibility = (item["visibility"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() ?? "list"
            guard visibility == "list" else { continue }

            seen.insert(key)
            let rawName = (item["display_name"] as? String) ?? (item["name"] as? String)
            let name = normalizeCodexDisplayName(rawName, slug: slug)
            let priority = (item["priority"] as? NSNumber)?.intValue ?? (1000 + idx)
            let levels = item["supported_reasoning_levels"] as? [[String: Any]]
            let hasReasoning = levels.map { !$0.isEmpty } ?? true

            entries.append(Entry(
                priority: priority,
                index: idx,
                model: CatalogModel(
                    id: slug,
                    name: name,
                    providerLabel: "Codex",
                    reasoning: hasReasoning,
                    behavesAs: "claude-opus-4-8"
                )
            ))
        }

        return entries
            .sorted { a, b in
                if a.priority != b.priority { return a.priority < b.priority }
                return a.index < b.index
            }
            .map(\.model)
    }
}

// MARK: - Codex Responses API Translators

public enum CodexTranslators {
    public static func resolveCodexModel(
        _ requested: String,
        defaultModel: String = "gpt-6.2-sol",
        knownCodexModels: [CatalogModel] = []
    ) -> String {
        var clean = requested.trimmingCharacters(in: .whitespacesAndNewlines)
        if clean.lowercased().hasPrefix("codex/") {
            clean = String(clean.dropFirst("codex/".count))
        }
        if let bracket = clean.firstIndex(of: "[") {
            clean = String(clean[..<bracket])
        }
        let lower = clean.lowercased()
        guard !lower.isEmpty else { return defaultModel }
        if lower.hasPrefix("gpt-") || lower.hasPrefix("o1") || lower.hasPrefix("o3") || lower.hasPrefix("o4") || lower.hasPrefix("codex")
            || knownCodexModels.contains(where: { $0.id.lowercased() == lower }) {
            return clean
        }
        if lower.contains("haiku") {
            return "gpt-6-luna"
        }
        return defaultModel
    }

    public static func resolveReasoningEffort(_ requestedEffort: String?, model: String) -> String? {
        guard let requestedEffort, let norm = ProxyTranslators.normalizeEffortLevel(requestedEffort) else {
            return nil
        }
        let lower = model.lowercased()
        // ChatGPT Responses wire API currently caps reasoning.effort at "max" even when
        // /backend-api/codex/models advertises "ultra"/"persistent" levels.
        let supportsMax = lower.hasPrefix("gpt-6") || lower.hasPrefix("gpt-7") || lower.hasPrefix("gpt-5.6") || lower.contains("codex-auto-review") || lower.hasPrefix("gpt-reserve")
        switch norm {
        case "none", "low": return "low"
        case "medium": return "medium"
        case "high": return "high"
        case "xhigh": return "xhigh"
        case "max", "ultra", "persistent": return supportsMax ? "max" : "xhigh"
        default: return nil
        }
    }

    private static func reasoningOptions(_ body: [String: Any], model: String) -> [String: String]? {
        var options: [String: String] = [:]
        options["effort"] = resolveReasoningEffort(ProxyTranslators.extractRequestedEffort(from: body), model: model)
        if let summary = (body["reasoning"] as? [String: Any])?["summary"] as? String,
           ["auto", "concise", "detailed"].contains(summary) {
            options["summary"] = summary
        }
        return options.isEmpty ? nil : options
    }

    public static let defaultInstructions = "You are a helpful coding assistant."

    /// Formats the first 16 bytes of a SHA-256 digest as a deterministic RFC-4122 UUID v5 string.
    private static func deterministicUUID(from seed: String) -> String {
        let digest = Array(SHA256.hash(data: Data(seed.utf8)))
        var bytes = Array(digest.prefix(16))
        bytes[6] = (bytes[6] & 0x0F) | 0x50 // version 5
        bytes[8] = (bytes[8] & 0x3F) | 0x80 // RFC 4122 variant
        let hex = bytes.map { String(format: "%02x", $0) }.joined()
        let p1 = hex.prefix(8)
        let p2 = hex.dropFirst(8).prefix(4)
        let p3 = hex.dropFirst(12).prefix(4)
        let p4 = hex.dropFirst(16).prefix(4)
        let p5 = hex.dropFirst(20).prefix(12)
        return "\(p1)-\(p2)-\(p3)-\(p4)-\(p5)"
    }

    // Hash the full first turn, not just its often-shared boilerplate. Normalize string/text
    // blocks and ignore transient cache hints. Preserve tool IDs, results and non-text inputs.
    private static func conversationAnchor(_ content: Any?) -> String {
        if let text = content as? String { return text }
        if let blocks = content as? [[String: Any]] {
            return blocks.map { block in
                if let text = block["text"] as? String { return text }
                let value = block.filter { $0.key != "cache_control" }
                guard let data = try? JSONSerialization.data(withJSONObject: value, options: [.sortedKeys, .withoutEscapingSlashes]) else { return "" }
                return String(decoding: data, as: UTF8.self)
            }.joined(separator: "\n")
        }
        return ""
    }

    /// Derives a stable per-conversation `prompt_cache_key` (and `session_id` header) for the Codex
    /// Responses API so consecutive turns of the same conversation route to the same KV-cache replica.
    public static func derivePromptCacheKey(
        from body: [String: Any],
        headers: [String: String] = [:],
        resolvedModel: String
    ) -> String {
        if let explicit = (body["prompt_cache_key"] as? String)?
            .trimmingCharacters(in: .whitespacesAndNewlines),
           !explicit.isEmpty, explicit.utf8.count <= 256, explicit.utf8.allSatisfy({ (32...126).contains($0) }) {
            return explicit
        }

        let lowerHeaders: [String: String] = Dictionary(
            headers.map { ($0.key.lowercased(), $0.value) },
            uniquingKeysWith: { _, latest in latest }
        )
        let agent = agentHeaders.compactMap { lowerHeaders[$0] }.first
        let scope = resolvedModel + (agent.map { "|agent:\($0)" } ?? "")
        for headerName in sessionHeaders {
            if let val = lowerHeaders[headerName]?.trimmingCharacters(in: .whitespacesAndNewlines),
               !val.isEmpty {
                return deterministicUUID(from: "codex-hdr|\(scope)|\(val)")
            }
        }

        let meta = body["metadata"] as? [String: Any] ?? [:]
        let uid = (meta["user_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let embedded = uid.hasPrefix("{") ? (try? JSONSerialization.jsonObject(with: Data(uid.utf8))) as? [String: Any] : nil
        if let session = nonblank(meta["session_id"]) ?? nonblank(embedded?["session_id"]) ?? nonblank(body["session_id"]) {
            return deterministicUUID(from: "codex-meta|\(scope)|\(session)")
        }
        if uid.contains("_session_") { return deterministicUUID(from: "codex-meta|\(scope)|\(uid)") }

        // A plain user ID is a namespace, not a conversation ID.
        var systemAnchor = conversationAnchor(body["system"])
        var firstTurnAnchor = ""
        if let rawMessages = body["messages"] as? [[String: Any]] {
            for msg in rawMessages {
                let role = ((msg["role"] as? String) ?? "user").lowercased()
                if role == "system" || role == "developer" {
                    if systemAnchor.isEmpty {
                        systemAnchor = conversationAnchor(msg["content"])
                    }
                    continue
                }
                firstTurnAnchor = "\(role):" + conversationAnchor(msg["content"])
                if let id = msg["tool_call_id"] as? String { firstTurnAnchor += "|call:\(id)" }
                if let calls = msg["tool_calls"] { firstTurnAnchor += "|calls:" + conversationAnchor(calls) }
                break
            }
        }
        let namespace = uid.isEmpty ? scope : "\(scope)|user:\(uid)"
        return deterministicUUID(from: "codex-conv|\(namespace)\0\(systemAnchor)\0\(firstTurnAnchor)")
    }

    private static let sessionHeaders = ["x-claude-code-session-id", "x-codex-session-id", "x-pi-session-id", "x-opencode-session-id",
                                         "x-opencode-session", "x-session-id", "session_id", "session-id"]
    private static let agentHeaders = ["x-claude-code-agent-id", "x-subagent-id", "x-agent-id"]

    /// Explicit conversations retain affinity even when their KV cache key changes.
    public static func conversationKey(from body: [String: Any], headers: [String: String] = [:], resolvedModel: String) -> String {
        var conversation = body
        conversation.removeValue(forKey: "prompt_cache_key")
        let meta = body["metadata"] as? [String: Any] ?? [:]
        let identity = derivePromptCacheKey(from: conversation, headers: headers, resolvedModel: resolvedModel)
        let uid = nonblank(meta["user_id"]) ?? ""
        let embedded = uid.hasPrefix("{") ? (try? JSONSerialization.jsonObject(with: Data(uid.utf8))) as? [String: Any] : nil
        let lowerHeaders = Dictionary(headers.map { ($0.key.lowercased(), $0.value) }, uniquingKeysWith: { _, latest in latest })
        var components = [identity]
        var explicitSession = uid.contains("_session_")
        for field in sessionHeaders + agentHeaders {
            let value = nonblank(lowerHeaders[field]) ?? ""
            if !value.isEmpty && sessionHeaders.contains(field) { explicitSession = true }
            components.append(value)
        }
        for source in [meta, embedded ?? [:], body] {
            for field in ["session_id", "agent_id", "subagent_id", "conversation_id"] {
                let value = nonblank(source[field]) ?? ""
                if !value.isEmpty && (field == "session_id" || field == "conversation_id") { explicitSession = true }
                components.append(value)
            }
        }
        // A cache key remains useful as a fallback discriminator when requests
        // otherwise have the same model, user and first message.
        if !explicitSession, nonblank(body["prompt_cache_key"]) != nil {
            components.append(derivePromptCacheKey(from: body, headers: headers, resolvedModel: resolvedModel))
        }
        return deterministicUUID(from: components.map { "\($0.utf8.count):\($0)" }.joined())
    }

    private static func requestedMaxOutputTokens(_ body: [String: Any]) -> Int? {
        for key in ["max_completion_tokens", "max_tokens"] {
            guard let number = body[key] as? NSNumber, CFGetTypeID(number) != CFBooleanGetTypeID(),
                  let value = Int(exactly: number), value > 0 else { continue }
            return max(16, value)
        }
        return nil
    }

    private static func normalizeCodexFunctionCallPairing(_ items: [[String: Any]]) -> [[String: Any]] {
        // Match only preceding calls. Keep images and other messages outside each parallel call/result group.
        var messages: [[String: Any]] = []
        var pending: [String: Int] = [:]
        var outputs: [Int: [String: Any]] = [:]
        for var item in items {
            let id = (item["call_id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            switch item["type"] as? String {
            case "function_call":
                let callID = id.isEmpty ? "call_idx_\(messages.count)" : id
                item["call_id"] = callID
                pending[callID] = messages.count
                messages.append(item)
            case "function_call_output":
                if !id.isEmpty, let index = pending.removeValue(forKey: id) {
                    item["call_id"] = id
                    outputs[index] = item
                    // Retain a boundary between sequential tool rounds until the second pass.
                    messages.append(item)
                } else if let text = item["output"] as? String, !text.isEmpty {
                    messages.append(["type": "message", "role": "user", "content": [["type": "input_text", "text": text]]])
                }
            default:
                messages.append(item)
            }
        }

        var result: [[String: Any]] = []
        var group: [[String: Any]] = []
        for (index, item) in messages.enumerated() {
            if item["type"] as? String == "function_call", let id = item["call_id"] as? String {
                group.append(outputs[index] ?? ["type": "function_call_output", "call_id": id, "output": "Tool execution interrupted"])
            } else if !group.isEmpty {
                result.append(contentsOf: group)
                group.removeAll()
            }
            if item["type"] as? String != "function_call_output" { result.append(item) }
        }
        result.append(contentsOf: group)
        if result.isEmpty {
            result.append(["type": "message", "role": "user", "content": [["type": "input_text", "text": " "]]])
        }
        return result
    }

    private static func normalizedToolSchema(_ raw: Any?) -> [String: Any] {
        var schema = raw as? [String: Any] ?? [:]
        if schema["type"] == nil || schema["type"] is NSNull { schema["type"] = "object" }
        if schema["type"] as? String == "object", !(schema["properties"] is [String: Any]) {
            schema["properties"] = [String: Any]()
        }
        return schema
    }

    public static func anthropicToCodexResponses(
        _ body: [String: Any],
        resolvedModel: String,
        promptCacheKey: String? = nil
    ) -> [String: Any] {
        var inputItems: [[String: Any]] = []

        // Emit client system prompt as a leading `role: "developer"` message inside `input` rather than
        // stuffing it into `instructions`. On `chatgpt.com/backend-api/codex/responses`, `instructions` is
        // NOT prompt-cached (0% cached_tokens), whereas `role: "developer"` in `input` is accepted (HTTP 200)
        // and cached at 99%+ alongside tool definitions and conversation history.
        if let sysStr = body["system"] as? String {
            let trimmed = sysStr.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty {
                inputItems.append([
                    "type": "message",
                    "role": "developer",
                    "content": [["type": "input_text", "text": trimmed]]
                ])
            }
        } else if let sysBlocks = body["system"] as? [[String: Any]] {
            let joined = sysBlocks.compactMap { $0["text"] as? String }.joined(separator: "\n\n")
            if !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                inputItems.append([
                    "type": "message",
                    "role": "developer",
                    "content": [["type": "input_text", "text": joined]]
                ])
            }
        }

        let rawMessages = (body["messages"] as? [[String: Any]]) ?? []
        for msg in rawMessages {
            let rawRole = ((msg["role"] as? String) ?? "user").lowercased()
            // ChatGPT Codex Responses API strictly rejects `role: "system"` in `input`
            // (HTTP 400 `{"detail":"System messages are not allowed"}`), but accepts `role: "developer"`
            // in-place (preserving prefix cache even when hooks inject mid-conversation reminders).
            if rawRole == "system" || rawRole == "developer" {
                let devText: String
                if let text = msg["content"] as? String {
                    devText = text.trimmingCharacters(in: .whitespacesAndNewlines)
                } else if let blocks = msg["content"] as? [[String: Any]] {
                    devText = blocks.compactMap { $0["text"] as? String }.joined(separator: "\n\n")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    devText = ""
                }
                if !devText.isEmpty {
                    inputItems.append([
                        "type": "message",
                        "role": "developer",
                        "content": [["type": "input_text", "text": devText]]
                    ])
                }
                continue
            }

            let role = (rawRole == "assistant") ? "assistant" : "user"
            if let text = msg["content"] as? String {
                let cType = (role == "assistant") ? "output_text" : "input_text"
                inputItems.append([
                    "type": "message",
                    "role": role,
                    "content": [["type": cType, "text": text]]
                ])
                continue
            }
            guard let blocks = msg["content"] as? [[String: Any]] else { continue }

            var textBlocks: [[String: Any]] = []
            func flushMessage() {
                if !textBlocks.isEmpty {
                    inputItems.append(["type": "message", "role": role, "content": textBlocks])
                    textBlocks.removeAll()
                }
            }

            for b in blocks {
                let bType = (b["type"] as? String) ?? ""
                switch bType {
                case "text":
                    if let t = b["text"] as? String, !t.isEmpty {
                        textBlocks.append(["type": role == "assistant" ? "output_text" : "input_text", "text": t])
                    }
                case "image":
                    if role != "assistant",
                       let src = b["source"] as? [String: Any],
                       (src["type"] as? String) == "base64",
                       let mt = src["media_type"] as? String,
                       let data = src["data"] as? String {
                        textBlocks.append(["type": "input_image", "image_url": "data:\(mt);base64,\(data)"])
                    }
                case "tool_use":
                    flushMessage()
                    let id = (b["id"] as? String) ?? "call_idx_\(inputItems.count)"
                    let name = (b["name"] as? String) ?? "tool"
                    let inputObj = (b["input"] as? [String: Any]) ?? [:]
                    let argsData = (try? JSONSerialization.data(withJSONObject: inputObj, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
                    let argsStr = String(data: argsData, encoding: .utf8) ?? "{}"
                    inputItems.append([
                        "type": "function_call",
                        "call_id": id,
                        "name": name,
                        "arguments": argsStr
                    ])
                case "tool_result":
                    flushMessage()
                    let tid = (b["tool_use_id"] as? String) ?? ""
                    let txt: String
                    var toolImages: [[String: Any]] = []
                    if let s = b["content"] as? String {
                        txt = s
                    } else if let arr = b["content"] as? [[String: Any]] {
                        txt = arr.compactMap { $0["text"] as? String }.joined(separator: "\n")
                        for tb in arr {
                            if (tb["type"] as? String) == "image",
                               let src = tb["source"] as? [String: Any],
                               (src["type"] as? String) == "base64",
                               let mt = src["media_type"] as? String,
                               let d = src["data"] as? String {
                                toolImages.append(["type": "input_image", "image_url": "data:\(mt);base64,\(d)"])
                            }
                        }
                    } else {
                        txt = ""
                    }
                    let isErr = (b["is_error"] as? Bool) == true
                    let trimmedLower = txt.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    let finalOutput: String
                    if !isErr {
                        finalOutput = txt
                    } else if trimmedLower.isEmpty {
                        finalOutput = "Error: Tool execution failed"
                    } else if trimmedLower.hasPrefix("error") || trimmedLower.hasPrefix("<tool_use_error>") {
                        finalOutput = txt
                    } else {
                        finalOutput = "Error: \(txt)"
                    }
                    inputItems.append([
                        "type": "function_call_output",
                        "call_id": tid,
                        "output": finalOutput
                    ])
                    if !toolImages.isEmpty {
                        inputItems.append(["type": "message", "role": "user", "content": toolImages])
                    }
                default:
                    break
                }
            }
            flushMessage()
        }
        inputItems = normalizeCodexFunctionCallPairing(inputItems)

        let cacheKey = promptCacheKey ?? derivePromptCacheKey(from: body, resolvedModel: resolvedModel)
        var payload: [String: Any] = [
            "model": resolvedModel,
            "instructions": defaultInstructions,
            "input": inputItems,
            "prompt_cache_key": cacheKey,
            "store": false,
            "stream": true
        ]
        payload["reasoning"] = reasoningOptions(body, model: resolvedModel)
        payload["max_output_tokens"] = requestedMaxOutputTokens(body)

        if let tools = body["tools"] as? [[String: Any]], !tools.isEmpty {
            let codexTools: [[String: Any]] = tools.compactMap { t in
                guard let name = t["name"] as? String, !name.isEmpty else { return nil }
                let params = normalizedToolSchema(t["input_schema"])
                var out: [String: Any] = [
                    "type": "function",
                    "name": name,
                    "parameters": params,
                    "strict": false
                ]
                if let desc = t["description"] as? String { out["description"] = desc }
                return out
            }
            if !codexTools.isEmpty {
                payload["tools"] = codexTools
                if let tc = mapAnthropicToolChoiceForCodex(body["tool_choice"]) {
                    payload["tool_choice"] = tc
                }
            }
        }
        return payload
    }

    private static func mapAnthropicToolChoiceForCodex(_ raw: Any?) -> Any? {
        guard let dict = raw as? [String: Any],
              let type = (dict["type"] as? String)?.lowercased() else { return nil }
        switch type {
        case "auto": return "auto"
        case "none": return "none"
        case "any": return "required"
        case "tool":
            if let name = dict["name"] as? String, !name.isEmpty {
                return ["type": "function", "name": name]
            }
            return "required"
        default:
            return nil
        }
    }

    private static func mapOpenAIToolChoiceForCodex(_ raw: Any?) -> Any? {
        if let str = raw as? String {
            switch str.lowercased() {
            case "auto", "none", "required": return str.lowercased()
            default: return nil
            }
        }
        if let dict = raw as? [String: Any],
           let fn = dict["function"] as? [String: Any],
           let name = fn["name"] as? String, !name.isEmpty {
            return ["type": "function", "name": name]
        }
        return nil
    }

    public static func openAIToCodexResponses(
        _ body: [String: Any],
        resolvedModel: String,
        promptCacheKey: String? = nil
    ) -> [String: Any] {
        var inputItems: [[String: Any]] = []

        let rawMessages = (body["messages"] as? [[String: Any]]) ?? []
        for msg in rawMessages {
            let role = ((msg["role"] as? String) ?? "user").lowercased()
            if role == "system" || role == "developer" {
                let devText: String
                if let s = msg["content"] as? String {
                    devText = s.trimmingCharacters(in: .whitespacesAndNewlines)
                } else if let arr = msg["content"] as? [[String: Any]] {
                    devText = arr.compactMap { $0["text"] as? String }.joined(separator: "\n")
                        .trimmingCharacters(in: .whitespacesAndNewlines)
                } else {
                    devText = ""
                }
                if !devText.isEmpty {
                    inputItems.append([
                        "type": "message",
                        "role": "developer",
                        "content": [["type": "input_text", "text": devText]]
                    ])
                }
                continue
            }
            if role == "tool" {
                let cid = (msg["tool_call_id"] as? String) ?? ""
                let outText: String
                var toolImages: [[String: Any]] = []
                if let s = msg["content"] as? String {
                    outText = s
                } else if let arr = msg["content"] as? [[String: Any]] {
                    outText = arr.compactMap { $0["text"] as? String }.joined(separator: "\n")
                    for tb in arr {
                        if (tb["type"] as? String) == "image_url",
                           let img = tb["image_url"] as? [String: Any],
                           let url = img["url"] as? String {
                            toolImages.append(["type": "input_image", "image_url": url])
                        }
                    }
                } else {
                    outText = ""
                }
                inputItems.append([
                    "type": "function_call_output",
                    "call_id": cid,
                    "output": outText
                ])
                if !toolImages.isEmpty {
                    inputItems.append(["type": "message", "role": "user", "content": toolImages])
                }
                continue
            }

            let targetRole = (role == "assistant") ? "assistant" : "user"
            let textType = (targetRole == "assistant") ? "output_text" : "input_text"
            var contentBlocks: [[String: Any]] = []
            if let s = msg["content"] as? String, !s.isEmpty {
                contentBlocks.append(["type": textType, "text": s])
            } else if let arr = msg["content"] as? [[String: Any]] {
                for b in arr {
                    if (b["type"] as? String) == "text", let t = b["text"] as? String {
                        contentBlocks.append(["type": textType, "text": t])
                    } else if targetRole == "user",
                              (b["type"] as? String) == "image_url",
                              let img = b["image_url"] as? [String: Any],
                              let url = img["url"] as? String {
                        contentBlocks.append(["type": "input_image", "image_url": url])
                    }
                }
            }
            if !contentBlocks.isEmpty {
                inputItems.append(["type": "message", "role": targetRole, "content": contentBlocks])
            }
            if let tcs = msg["tool_calls"] as? [[String: Any]] {
                for tc in tcs {
                    let fn = (tc["function"] as? [String: Any]) ?? [:]
                    let argsStr: String
                    if let rawStr = fn["arguments"] as? String {
                        argsStr = rawStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "{}" : rawStr
                    } else if let argsDict = fn["arguments"] as? [String: Any],
                              let d = try? JSONSerialization.data(withJSONObject: argsDict, options: [.sortedKeys, .withoutEscapingSlashes]),
                              let s = String(data: d, encoding: .utf8) {
                        argsStr = s
                    } else {
                        argsStr = "{}"
                    }
                    inputItems.append([
                        "type": "function_call",
                        "call_id": (tc["id"] as? String) ?? "call_idx_\(inputItems.count)",
                        "name": (fn["name"] as? String) ?? "tool",
                        "arguments": argsStr
                    ])
                }
            }
        }
        inputItems = normalizeCodexFunctionCallPairing(inputItems)

        let cacheKey = promptCacheKey ?? derivePromptCacheKey(from: body, resolvedModel: resolvedModel)
        var payload: [String: Any] = [
            "model": resolvedModel,
            "instructions": defaultInstructions,
            "input": inputItems,
            "prompt_cache_key": cacheKey,
            "store": false,
            "stream": true
        ]
        payload["reasoning"] = reasoningOptions(body, model: resolvedModel)
        payload["max_output_tokens"] = requestedMaxOutputTokens(body)
        if let tools = body["tools"] as? [[String: Any]], !tools.isEmpty {
            let codexTools: [[String: Any]] = tools.compactMap { t in
                guard let fn = t["function"] as? [String: Any],
                      let name = fn["name"] as? String, !name.isEmpty else { return nil }
                let params = normalizedToolSchema(fn["parameters"])
                var out: [String: Any] = [
                    "type": "function",
                    "name": name,
                    "parameters": params,
                    "strict": (fn["strict"] as? Bool) ?? false
                ]
                if let desc = fn["description"] as? String { out["description"] = desc }
                return out
            }
            if !codexTools.isEmpty {
                payload["tools"] = codexTools
                if let tc = mapOpenAIToolChoiceForCodex(body["tool_choice"]) {
                    payload["tool_choice"] = tc
                }
            }
        }
        return payload
    }

    // MARK: - Shared Codex stream metadata

    private static func readUsage(_ root: [String: Any], input: inout Int, output: inout Int, cached: inout Int) {
        let response = root["response"] as? [String: Any] ?? root
        guard let usage = response["usage"] as? [String: Any] else { return }
        input = (usage["input_tokens"] as? NSNumber)?.intValue ?? input
        output = (usage["output_tokens"] as? NSNumber)?.intValue ?? output
        if let details = usage["input_tokens_details"] as? [String: Any],
           let count = (details["cached_tokens"] as? NSNumber)?.intValue {
            cached = max(cached, count)
        }
    }

    static func validTerminal(_ root: [String: Any]) -> Bool {
        guard let type = root["type"] as? String, type == "response.completed" || type == "response.incomplete",
              let response = root["response"] as? [String: Any] else { return false }
        if ProxyTranslators.upstreamError(root) != nil { return false }
        if let status = response["status"] { return (status as? String).map { type == "response.\($0)" } ?? false }
        return true
    }

    private static func streamFailure(_ root: [String: Any]) -> (message: String, code: String?, error: [String: Any]) {
        let cancelled = root["type"] as? String == "response.cancelled"
        let error = ((root["response"] as? [String: Any])?["error"] as? [String: Any])
            ?? (root["error"] as? [String: Any]) ?? [:]
        let message = (error["message"] as? String) ?? (root["message"] as? String)
            ?? (cancelled ? "Codex response cancelled" : "Codex upstream error")
        let code = (error["code"] as? String) ?? (error["type"] as? String) ?? (root["code"] as? String)
        return (message, code ?? (cancelled ? "cancelled" : nil), error)
    }

    private struct ToolIndices {
        private var itemIds: [String: Int] = [:]
        private var outputIndices: [Int: Int] = [:]

        mutating func register(_ index: Int, item: [String: Any], root: [String: Any]) {
            for id in [item["id"], item["call_id"]].compactMap({ $0 as? String }) where !id.isEmpty {
                itemIds[id] = index
            }
            if let output = root["output_index"] as? Int { outputIndices[output] = index }
        }

        func lookup(_ root: [String: Any], item: [String: Any]? = nil, fallback: Int? = nil) -> Int? {
            for raw in [item?["id"], item?["call_id"], root["item_id"], root["call_id"]] {
                if let id = raw as? String, let index = itemIds[id] { return index }
            }
            if let output = root["output_index"] as? Int { return outputIndices[output] }
            return root["item_id"] == nil && root["call_id"] == nil ? fallback : nil
        }
    }

    private static func nonblank(_ value: Any?) -> String? {
        guard let s = value as? String, !s.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
        return s
    }

    // Buffer each invocation until its item is complete. A tool_use start with
    // input:{} is itself actionable for some clients, even without any deltas.
    private struct ToolCall {
        var id: String
        var name: String
        var arguments = ""
        var done = false
        var rejected = false

        func validated(requireDone: Bool) -> Self? {
            guard !rejected, done || !requireDone else { return nil }
            var call = self
            if call.arguments.isEmpty && !requireDone { call.arguments = "{}" }
            guard (try? JSONSerialization.jsonObject(with: Data(call.arguments.utf8))) is [String: Any] else { return nil }
            return call
        }
    }

    private struct ToolBuffer {
        var calls: [ToolCall] = []
        private var indices = ToolIndices()
        private var cursor = 0

        mutating func process(_ root: [String: Any], type: String) {
            if type == "response.function_call_arguments.done" {
                // The arguments may be complete before the item is. Still wait
                // for output_item.done to confirm the call on an incomplete turn.
                guard let index = indices.lookup(root, fallback: calls.indices.last), !calls[index].done,
                      let arguments = root["arguments"] as? String else { return }
                calls[index].arguments = arguments
                return
            }
            if type == "response.function_call_arguments.delta" {
                guard let delta = root["delta"] as? String,
                      let index = indices.lookup(root, fallback: calls.indices.last), !calls[index].done else { return }
                calls[index].arguments += delta
                return
            }
            guard let item = root["item"] as? [String: Any], item["type"] as? String == "function_call" else { return }
            let index = indices.lookup(root, item: item) ?? calls.count
            if index == calls.count {
                calls.append(ToolCall(id: nonblank(item["id"]) ?? "call_\(UUID().uuidString.prefix(12))", name: "tool"))
            }
            indices.register(index, item: item, root: root)
            guard !calls[index].done else { return }
            if let id = nonblank(item["call_id"]) { calls[index].id = id }
            if let name = nonblank(item["name"]) { calls[index].name = name }
            if let args = nonblank(item["arguments"]) { calls[index].arguments = args }
            if type == "response.output_item.done" {
                calls[index].done = true
                calls[index].rejected = (item["status"] as? String).map { $0 != "completed" } ?? false
            }
        }

        var pendingIndex: Int? { cursor < calls.count ? calls.indices.last : nil }

        mutating func drain(final: Bool = false, incomplete: Bool = false) -> [(Int, ToolCall?)] {
            var output: [(Int, ToolCall?)] = []
            while cursor < calls.count, final || calls[cursor].done {
                let call = calls[cursor]
                // A missing argument value may be a zero-argument call only on normal completion.
                if !final && call.arguments.isEmpty { break }
                output.append((cursor, call.validated(requireDone: incomplete || !final)))
                calls[cursor].arguments = ""
                cursor += 1
            }
            return output
        }
    }

    // MARK: - Codex SSE -> Anthropic SSE

    public final class CodexToAnthropicSSEConverter {

        private let requestedModel: String
        private let messageId: String
        private var started = false
        private var blockIndex = 0
        private var openBlockType: String? = nil
        private var hasToolUse = false
        private var inputTokens = 0
        private var outputTokens = 0
        private var cachedInputTokens = 0
        private var tools = ToolBuffer()
        private var trailingDeltas: [Int: [(kind: String, delta: String)]] = [:]
        private var incomplete = false
        public private(set) var failureBody: Data?
        private var stopReasonOverride: String? = nil
        public private(set) var failedErrorMessage: String? = nil
        public private(set) var failedErrorCode: String? = nil

        public init(requestedModel: String, messageId: String = "msg_\(UUID().uuidString.prefix(16))") {
            self.requestedModel = requestedModel
            self.messageId = messageId
        }

        public func processEvent(_ data: Data) -> [String] {
            if failedErrorMessage != nil { return [] }
            guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = root["type"] as? String else { return [] }
            var events: [String] = []
            readUsage(root, input: &inputTokens, output: &outputTokens, cached: &cachedInputTokens)

            switch type {
            case "response.created":
                let rid = ((root["response"] as? [String: Any])?["id"] as? String) ?? messageId
                ensureStarted(&events, id: rid)
            case "response.reasoning_summary_text.delta", "response.output_text.delta":
                if let delta = root["delta"] as? String, !delta.isEmpty {
                    ensureStarted(&events, id: nil)
                    let kind = type == "response.output_text.delta" ? "text" : "thinking"
                    if let key = tools.pendingIndex {
                        // Anthropic requires contiguous JSON. Queue behind all tools already announced.
                        trailingDeltas[key, default: []].append((kind, delta))
                    } else {
                        emitText(kind: kind, delta: delta, events: &events)
                    }
                }
            case "response.output_item.added", "response.output_item.done", "response.function_call_arguments.delta", "response.function_call_arguments.done":
                tools.process(root, type: type)
                drainTools(&events)
            case "response.incomplete":
                incomplete = true
                if let resp = root["response"] as? [String: Any], let details = resp["incomplete_details"] as? [String: Any] {
                    if details["reason"] as? String == "max_output_tokens" { stopReasonOverride = "max_tokens" }
                    if details["reason"] as? String == "content_filter" { stopReasonOverride = "refusal" }
                }
            case "response.cancelled", "response.failed", "error":
                let failure = streamFailure(root)
                failedErrorMessage = failure.message
                failedErrorCode = failure.code
                failureBody = failure.error.isEmpty ? data : try? JSONSerialization.data(withJSONObject: failure.error)
                trailingDeltas.removeAll()
                tools = ToolBuffer()
                closeCurrent(&events)
                events.append(sse("error", [
                    "type": "error",
                    "error": ["type": "api_error", "message": failure.message]
                ]))
            default:
                break
            }
            return events
        }

        public func finish() -> [String] {
            if failedErrorMessage != nil { return [] }
            var events: [String] = []
            ensureStarted(&events, id: nil)
            drainTools(&events, final: true)
            closeCurrent(&events)

            let finalStopReason = stopReasonOverride ?? (hasToolUse ? "tool_use" : "end_turn")
            var usageDict: [String: Any] = ["output_tokens": outputTokens]
            if inputTokens > 0 {
                usageDict["input_tokens"] = max(0, inputTokens - cachedInputTokens)
            }
            if cachedInputTokens > 0 {
                usageDict["cache_read_input_tokens"] = cachedInputTokens
            }
            events.append(sse("message_delta", [
                "type": "message_delta",
                "delta": ["stop_reason": finalStopReason, "stop_sequence": NSNull()],
                "usage": usageDict
            ]))
            events.append(sse("message_stop", ["type": "message_stop"]))
            return events
        }

        private func emitText(kind: String, delta: String, events: inout [String]) {
            if openBlockType != kind {
                closeCurrent(&events)
                openBlockType = kind
                events.append(sse("content_block_start", [
                    "type": "content_block_start", "index": blockIndex,
                    "content_block": ["type": kind, kind: ""]
                ]))
            }
            events.append(sse("content_block_delta", [
                "type": "content_block_delta", "index": blockIndex,
                "delta": ["type": "\(kind)_delta", kind: delta]
            ]))
        }

        private func drainTools(_ events: inout [String], final: Bool = false) {
            for (index, call) in tools.drain(final: final, incomplete: incomplete) {
                if let call { emitBufferedTool(call, events: &events) }
                for part in trailingDeltas.removeValue(forKey: index) ?? [] {
                    emitText(kind: part.kind, delta: part.delta, events: &events)
                }
            }
        }

        private func emitBufferedTool(_ tool: ToolCall, events: inout [String]) {
            ensureStarted(&events, id: nil)
            hasToolUse = true
            closeCurrent(&events)
            events.append(sse("content_block_start", [
                "type": "content_block_start",
                "index": blockIndex,
                "content_block": ["type": "tool_use", "id": tool.id, "name": tool.name, "input": [String: Any]()]
            ]))
            let payload = tool.arguments
            events.append(sse("content_block_delta", [
                "type": "content_block_delta",
                "index": blockIndex,
                "delta": ["type": "input_json_delta", "partial_json": payload]
            ]))
            events.append(sse("content_block_stop", ["type": "content_block_stop", "index": blockIndex]))
            blockIndex += 1
        }

        private func ensureStarted(_ events: inout [String], id: String?) {
            guard !started else { return }
            started = true
            events.append(sse("message_start", [
                "type": "message_start",
                "message": [
                    "id": id ?? messageId,
                    "type": "message",
                    "role": "assistant",
                    "model": requestedModel,
                    "content": [],
                    "stop_reason": NSNull(),
                    "stop_sequence": NSNull(),
                    "usage": ["input_tokens": inputTokens, "output_tokens": 0]
                ]
            ]))
        }

        private func closeCurrent(_ events: inout [String]) {
            if openBlockType != nil {
                events.append(sse("content_block_stop", ["type": "content_block_stop", "index": blockIndex]))
                blockIndex += 1
                openBlockType = nil
            }
        }

        private func sse(_ event: String, _ json: [String: Any]) -> String {
            let d = (try? JSONSerialization.data(withJSONObject: json)) ?? Data("{}".utf8)
            return "event: \(event)\ndata: \(String(data: d, encoding: .utf8) ?? "{}")\n\n"
        }
    }

    // MARK: - Codex SSE -> OpenAI SSE

    public final class CodexToOpenAISSEConverter {
        private let requestedModel: String
        private let completionId: String
        private let created: Int
        private var sentRole = false
        private var toolIndex = -1
        private var hasToolUse = false
        private var tools = ToolBuffer()
        private var incomplete = false
        public private(set) var failureBody: Data?
        private var finishReasonOverride: String? = nil
        public private(set) var failedErrorMessage: String? = nil
        public private(set) var failedErrorCode: String? = nil
        private var inputTokens = 0
        private var outputTokens = 0
        private var cachedInputTokens = 0

        public init(requestedModel: String, completionId: String = "chatcmpl-\(UUID().uuidString.prefix(16))") {
            self.requestedModel = requestedModel
            self.completionId = completionId
            self.created = Int(Date().timeIntervalSince1970)
        }

        public func processEvent(_ data: Data) -> [String] {
            if failedErrorMessage != nil { return [] }
            guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = root["type"] as? String else { return [] }

            readUsage(root, input: &inputTokens, output: &outputTokens, cached: &cachedInputTokens)
            switch type {
            case "response.reasoning_summary_text.delta":
                guard let delta = root["delta"] as? String, !delta.isEmpty else { return [] }
                var d: [String: Any] = ["reasoning_content": delta]
                if !sentRole { d["role"] = "assistant"; sentRole = true }
                return [chunk(delta: d, finishReason: nil)]
            case "response.output_text.delta":
                guard let delta = root["delta"] as? String, !delta.isEmpty else { return [] }
                var d: [String: Any] = ["content": delta]
                if !sentRole { d["role"] = "assistant"; sentRole = true }
                return [chunk(delta: d, finishReason: nil)]
            case "response.output_item.added", "response.output_item.done", "response.function_call_arguments.delta", "response.function_call_arguments.done":
                tools.process(root, type: type)
                return drainTools()
            case "response.incomplete":
                incomplete = true
                if let resp = root["response"] as? [String: Any], let details = resp["incomplete_details"] as? [String: Any] {
                    if details["reason"] as? String == "max_output_tokens" { finishReasonOverride = "length" }
                    if details["reason"] as? String == "content_filter" { finishReasonOverride = "content_filter" }
                }
                return []
            case "response.cancelled", "response.failed", "error":
                let failure = streamFailure(root)
                failedErrorMessage = failure.message
                failedErrorCode = failure.code
                failureBody = failure.error.isEmpty ? data : try? JSONSerialization.data(withJSONObject: failure.error)
                let payload: [String: Any] = ["error": ["message": failure.message, "type": "proxy_error"]]
                let d = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
                return ["data: \(String(data: d, encoding: .utf8) ?? "{}")\n\n", "data: [DONE]\n\n"]
            default:
                return []
            }
        }

        public func finish() -> [String] {
            if failedErrorMessage != nil { return [] }
            var out = drainTools(final: true)
            let reason = finishReasonOverride ?? (hasToolUse ? "tool_calls" : "stop")
            var finishDelta: [String: Any] = [:]
            if !sentRole { finishDelta["role"] = "assistant"; sentRole = true }
            out.append(chunk(delta: finishDelta, finishReason: reason))
            if inputTokens > 0 || outputTokens > 0 {
                var usageObj: [String: Any] = [
                    "prompt_tokens": inputTokens,
                    "completion_tokens": outputTokens,
                    "total_tokens": inputTokens + outputTokens
                ]
                if cachedInputTokens > 0 {
                    usageObj["prompt_tokens_details"] = ["cached_tokens": cachedInputTokens]
                }
                let usagePayload: [String: Any] = [
                    "id": completionId,
                    "object": "chat.completion.chunk",
                    "created": created,
                    "model": requestedModel,
                    "choices": [],
                    "usage": usageObj
                ]
                let d = (try? JSONSerialization.data(withJSONObject: usagePayload)) ?? Data("{}".utf8)
                out.append("data: \(String(data: d, encoding: .utf8) ?? "{}")\n\n")
            }
            out.append("data: [DONE]\n\n")
            return out
        }

        private func drainTools(final: Bool = false) -> [String] {
            let ready = tools.drain(final: final, incomplete: incomplete)
            return ready.compactMap { _, tool in
                guard let tool else { return nil }
                hasToolUse = true
                toolIndex += 1
                var delta: [String: Any] = ["tool_calls": [[
                    "index": toolIndex, "id": tool.id, "type": "function",
                    "function": ["name": tool.name, "arguments": tool.arguments]
                ]]]
                if !sentRole { delta["role"] = "assistant"; sentRole = true }
                return chunk(delta: delta, finishReason: nil)
            }
        }

        private func chunk(delta: [String: Any], finishReason: String?) -> String {
            let frVal: Any = finishReason ?? NSNull()
            let payload: [String: Any] = [
                "id": completionId,
                "object": "chat.completion.chunk",
                "created": created,
                "model": requestedModel,
                "choices": [["index": 0, "delta": delta, "finish_reason": frVal]]
            ]
            let d = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
            return "data: \(String(data: d, encoding: .utf8) ?? "{}")\n\n"
        }
    }

    // MARK: - Codex SSE Aggregator (for non-streaming clients)

    public final class CodexResponseAggregator {
        private var responseId: String? = nil
        private var textParts: [String] = []
        private var thoughtParts: [String] = []
        private var tools = ToolBuffer()
        public private(set) var sawTerminal = false
        private var inputTokens = 0
        private var outputTokens = 0
        private var cachedInputTokens = 0
        private var incompleteReason: String?
        public private(set) var failureBody: Data?
        public private(set) var failedErrorMessage: String? = nil
        public private(set) var failedErrorCode: String? = nil

        public init() {}

        public func processEvent(_ data: Data) {
            if failedErrorMessage != nil { return }
            guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = root["type"] as? String else { return }
            readUsage(root, input: &inputTokens, output: &outputTokens, cached: &cachedInputTokens)

            switch type {
            case "response.created":
                if let resp = root["response"] as? [String: Any], let id = resp["id"] as? String {
                    responseId = id
                }
            case "response.reasoning_summary_text.delta":
                if let d = root["delta"] as? String { thoughtParts.append(d) }
            case "response.output_text.delta":
                if let d = root["delta"] as? String { textParts.append(d) }
            case "response.output_item.added", "response.output_item.done", "response.function_call_arguments.delta", "response.function_call_arguments.done":
                tools.process(root, type: type)
            case "response.completed", "response.incomplete":
                sawTerminal = CodexTranslators.validTerminal(root)
                if type == "response.incomplete" {
                    let response = root["response"] as? [String: Any]
                    incompleteReason = (response?["incomplete_details"] as? [String: Any])?["reason"] as? String ?? "unknown"
                }
            case "response.cancelled", "response.failed", "error":
                let failure = streamFailure(root)
                failedErrorMessage = failure.message
                failedErrorCode = failure.code
                failureBody = failure.error.isEmpty ? data : try? JSONSerialization.data(withJSONObject: failure.error)
            default:
                break
            }
        }

        public func buildAnthropicJSON(requestedModel: String) -> Data {
            let toolCalls = tools.calls.compactMap { $0.validated(requireDone: incompleteReason != nil) }
            var blocks: [[String: Any]] = []
            let thoughts = thoughtParts.joined()
            if !thoughts.isEmpty { blocks.append(["type": "thinking", "thinking": thoughts]) }
            let text = textParts.joined()
            if !text.isEmpty { blocks.append(["type": "text", "text": text]) }
            for tc in toolCalls {
                guard let inputObj = try? JSONSerialization.jsonObject(with: Data(tc.arguments.utf8)) as? [String: Any] else { continue }
                blocks.append(["type": "tool_use", "id": tc.id, "name": tc.name, "input": inputObj])
            }
            if blocks.isEmpty { blocks.append(["type": "text", "text": ""]) }
            var usageDict: [String: Any] = [
                "input_tokens": max(0, inputTokens - cachedInputTokens),
                "output_tokens": outputTokens
            ]
            if cachedInputTokens > 0 {
                usageDict["cache_read_input_tokens"] = cachedInputTokens
            }
            let obj: [String: Any] = [
                "id": responseId ?? "msg_\(UUID().uuidString.prefix(16))",
                "type": "message",
                "role": "assistant",
                "model": requestedModel,
                "content": blocks,
                "stop_reason": incompleteReason == "content_filter" ? "refusal" :
                    (incompleteReason == "max_output_tokens" ? "max_tokens" : (toolCalls.isEmpty ? "end_turn" : "tool_use")),
                "stop_sequence": NSNull(),
                "usage": usageDict
            ]
            return (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
        }

        public func buildOpenAIJSON(requestedModel: String) -> Data {
            let toolCalls = tools.calls.compactMap { $0.validated(requireDone: incompleteReason != nil) }
            var msg: [String: Any] = ["role": "assistant"]
            let text = textParts.joined()
            msg["content"] = text.isEmpty && !toolCalls.isEmpty ? NSNull() : text
            let thoughts = thoughtParts.joined()
            if !thoughts.isEmpty { msg["reasoning_content"] = thoughts }
            if !toolCalls.isEmpty {
                msg["tool_calls"] = toolCalls.map { tc in
                    [
                        "id": tc.id,
                        "type": "function",
                        "function": ["name": tc.name, "arguments": nonblank(tc.arguments) ?? "{}"]
                    ]
                }
            }
            var usageObj: [String: Any] = [
                "prompt_tokens": inputTokens,
                "completion_tokens": outputTokens,
                "total_tokens": inputTokens + outputTokens
            ]
            if cachedInputTokens > 0 {
                usageObj["prompt_tokens_details"] = ["cached_tokens": cachedInputTokens]
            }
            let obj: [String: Any] = [
                "id": responseId ?? "chatcmpl-\(UUID().uuidString.prefix(16))",
                "object": "chat.completion",
                "created": Int(Date().timeIntervalSince1970),
                "model": requestedModel,
                "choices": [[
                    "index": 0,
                    "message": msg,
                    "finish_reason": incompleteReason == "content_filter" ? "content_filter" :
                        (incompleteReason == "max_output_tokens" ? "length" : (toolCalls.isEmpty ? "stop" : "tool_calls"))
                ]],
                "usage": usageObj
            ]
            return (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
        }
    }
}
