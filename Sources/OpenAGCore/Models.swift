import Foundation

// MARK: - Patcher Models

public enum TargetKind: String, CaseIterable, Identifiable, Sendable {
    case agy
    case ide
    case manager

    public var id: String { rawValue }

    public var title: String {
        switch self {
        case .agy: return "Antigravity CLI (agy)"
        case .ide: return "Antigravity IDE"
        case .manager: return "Antigravity Manager"
        }
    }

    public var subtitle: String {
        switch self {
        case .agy: return "CLI binary · eligibility gate bypass"
        case .ide: return "IDE main.js · isGoogleInternal bypass"
        case .manager: return "language_server · hasValidAuth bypass"
        }
    }

    public var iconName: String {
        switch self {
        case .agy: return "terminal.fill"
        case .ide: return "chevron.left.forwardslash.chevron.right"
        case .manager: return "server.rack"
        }
    }

    public var backupExtension: String {
        switch self {
        case .agy, .manager: return ".agybak"
        case .ide: return ".bak"
        }
    }
}

public enum PatchStatus: Equatable, Sendable {
    case scanning
    case notFound
    case unpatched(details: String)
    case patched(details: String)
    case error(String)

    public var badgeText: String {
        switch self {
        case .scanning: return "Scanning…"
        case .notFound: return "Not found"
        case .unpatched: return "Unpatched"
        case .patched: return "Patched"
        case .error: return "Error"
        }
    }
}

public struct TargetState: Identifiable, Sendable {
    public let kind: TargetKind
    public var path: String?
    public var version: String?
    public var fileSize: Int64 = 0
    public var hasBackup: Bool = false
    public var isWriteLocked: Bool = false
    public var isWritable: Bool = true
    public var status: PatchStatus = .scanning
    public var scanDurationMs: Int?

    public init(kind: TargetKind) {
        self.kind = kind
    }

    public var id: TargetKind { kind }
    public var isFound: Bool {
        if case .notFound = status { return false }
        return path != nil
    }
}

// MARK: - Account & Quota Models

public struct OAuthTokenData: Codable, Equatable, Sendable {
    public var accessToken: String
    public var refreshToken: String
    public var expiresIn: Int
    public var expiryTimestamp: Int64 // Unix seconds
    public var tokenType: String
    public var idToken: String?

    public init(
        accessToken: String,
        refreshToken: String,
        expiresIn: Int = 3600,
        expiryTimestamp: Int64 = 0,
        tokenType: String = "Bearer",
        idToken: String? = nil
    ) {
        self.accessToken = accessToken
        self.refreshToken = refreshToken
        self.expiresIn = expiresIn
        self.expiryTimestamp = expiryTimestamp
        self.tokenType = tokenType
        self.idToken = idToken
    }

    public var normalizedExpiryTimestamp: Int64 {
        expiryTimestamp > 10_000_000_000 ? expiryTimestamp / 1000 : expiryTimestamp
    }

    public var isExpiredOrExpiringSoon: Bool {
        let now = Int64(Date().timeIntervalSince1970)
        return accessToken.isEmpty || normalizedExpiryTimestamp <= now + 300
    }
}

public struct ModelQuota: Codable, Equatable, Identifiable, Sendable {
    public var id: String { name }
    public var name: String
    public var displayName: String?
    public var percentage: Int // 0..100
    public var resetTime: String // ISO-8601 or empty

    // Legacy records contain only the limiting variant. New records retain independent resets.
    struct Variant: Codable, Equatable, Sendable {
        let percentage: Int
        let resetTime: String
    }
    var variants: [Variant]?

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        try self.init(name: c.decode(String.self, forKey: .name),
                      displayName: c.decodeIfPresent(String.self, forKey: .displayName),
                      percentage: c.decode(Int.self, forKey: .percentage),
                      resetTime: c.decodeIfPresent(String.self, forKey: .resetTime) ?? "")
        variants = try c.decodeIfPresent([Variant].self, forKey: .variants)
    }

    public init(name: String, displayName: String? = nil, percentage: Int, resetTime: String = "") {
        self.name = name
        self.displayName = displayName
        self.percentage = max(0, min(100, percentage))
        self.resetTime = resetTime
    }

    public var label: String {
        if let displayName, !displayName.isEmpty { return displayName }
        return name
    }

    public func effectivePercentage(now: Date = Date()) -> Int {
        func effective(_ value: Int, _ reset: String) -> Int {
            if value < 100, let date = QuotaFormatting.parseISO8601(reset), date <= now { return 100 }
            return min(100, max(0, value))
        }
        return variants?.lazy.map { effective($0.percentage, $0.resetTime) }.min()
            ?? effective(percentage, resetTime)
    }

    /// Priority rank for displaying newest / flagship models first (Gemini 4 & Claude at top).
    public var sortPriority: (Int, Int, String) {
        let lower = "\(name) \(label)".lowercased()
        if lower.contains("gemini-4") || lower.contains("gemini 4") || lower.contains("helium") {
            let sub: Int
            if lower.contains("neon") { sub = 0 }
            else if lower.contains("carbon") { sub = 1 }
            else if lower.contains("hydrogen") { sub = 2 }
            else if lower.contains("helium") { sub = 3 }
            else if lower.contains("argon") { sub = 4 }
            else { sub = 9 }
            return (0, sub, label.lowercased())
        }
        if lower.contains("claude") {
            let sub: Int
            if lower.contains("opus") { sub = 0 }
            else if lower.contains("sonnet") { sub = 1 }
            else if lower.contains("haiku") { sub = 2 }
            else { sub = 9 }
            return (1, sub, label.lowercased())
        }
        if lower.contains("gpt") {
            return (2, 0, label.lowercased())
        }
        if lower.contains("gemini-3") || lower.contains("gemini 3") {
            let sub: Int
            if lower.contains("pro") { sub = 0 }
            else if lower.contains("flash-image") || lower.contains("flash image") { sub = 4 }
            else if lower.contains("flash-lite") || lower.contains("flash lite") { sub = 3 }
            else if lower.contains("flash") { sub = 1 }
            else { sub = 2 }
            return (3, sub, label.lowercased())
        }
        return (10, 0, label.lowercased())
    }

    public static func sortedForDisplay(_ models: [ModelQuota]) -> [ModelQuota] {
        models.sorted { a, b in
            let pa = a.sortPriority
            let pb = b.sortPriority
            if pa.0 != pb.0 { return pa.0 < pb.0 }
            if pa.1 != pb.1 { return pa.1 < pb.1 }
            return pa.2.localizedCaseInsensitiveCompare(pb.2) == .orderedAscending
        }
    }
}

public struct QuotaBucket: Codable, Equatable, Identifiable, Sendable {
    public var id: String { "\(bucketId)-\(window)" }
    public var bucketId: String
    public var window: String
    public var remainingFraction: Double // 0.0..1.0
    public var resetTime: String
    public var displayName: String?

    public init(
        bucketId: String,
        window: String,
        remainingFraction: Double,
        resetTime: String,
        displayName: String? = nil
    ) {
        self.bucketId = bucketId
        self.window = window
        self.remainingFraction = max(0.0, min(1.0, remainingFraction))
        self.resetTime = resetTime
        self.displayName = displayName
    }

    public var percentage: Int {
        Int(floor(max(0.0, min(1.0, remainingFraction)) * 100.0 + 1e-9))
    }

    public func effectivePercentage(now: Date = Date()) -> Int {
        let base = percentage
        if base < 100,
           let resetDate = QuotaFormatting.parseISO8601(resetTime),
           resetDate <= now {
            return 100
        }
        return base
    }

    public var shortWindowLabel: String {
        let w = window.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let b = bucketId.lowercased()
        if w == "5h" || b.contains("5h") { return "5h" }
        if w == "weekly" || w == "7d" || b.contains("weekly") || b.contains("7d") { return "7d" }
        if !w.isEmpty { return w }
        if let disp = displayName, !disp.isEmpty { return disp }
        return bucketId
    }

    public var windowSortOrder: Int {
        let w = window.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let b = bucketId.lowercased()
        if w == "5h" || b.contains("5h") { return 0 }
        if w == "daily" || w == "24h" || b.contains("daily") { return 1 }
        if w == "weekly" || w == "7d" || b.contains("weekly") || b.contains("7d") { return 2 }
        return 3
    }
}

public struct QuotaGroup: Codable, Equatable, Identifiable, Sendable {
    public var id: String { displayName }
    public var displayName: String
    public var description: String?
    public var buckets: [QuotaBucket]

    public init(displayName: String, description: String? = nil, buckets: [QuotaBucket]) {
        self.displayName = displayName
        self.description = description
        self.buckets = buckets
    }

    /// Returns buckets sorted with short window (`5h`) first, then longer window (`7d` / `weekly`).
    public var orderedBuckets: [QuotaBucket] {
        buckets.sorted { a, b in
            if a.windowSortOrder != b.windowSortOrder { return a.windowSortOrder < b.windowSortOrder }
            return a.bucketId < b.bucketId
        }
    }
}

public struct AccountQuota: Codable, Equatable, Sendable {
    public var models: [ModelQuota]
    public var quotaGroups: [QuotaGroup]
    public var subscriptionTier: String?
    public var tierDisplayName: String?
    public var isTrial: Bool?
    public var projectId: String?
    public var isForbidden: Bool
    public var forbiddenReason: String?
    public var validationRequired: Bool?
    public var validationURL: String?
    public var validationMessage: String?
    public var lastUpdated: Int64 // Unix seconds
    /// Created only for a successful catalog fetch. Compare with the ID from the probe, not the cached account.
    public var refreshID: UUID?
    public var groupsFetched: Bool?

    public init(
        models: [ModelQuota] = [],
        quotaGroups: [QuotaGroup] = [],
        subscriptionTier: String? = nil,
        tierDisplayName: String? = nil,
        isTrial: Bool? = nil,
        projectId: String? = nil,
        isForbidden: Bool = false,
        forbiddenReason: String? = nil,
        validationRequired: Bool? = nil,
        validationURL: String? = nil,
        validationMessage: String? = nil,
        lastUpdated: Int64 = Int64(Date().timeIntervalSince1970),
        refreshID: UUID? = nil,
        groupsFetched: Bool? = nil
    ) {
        self.models = models
        self.quotaGroups = quotaGroups
        self.subscriptionTier = subscriptionTier
        self.tierDisplayName = tierDisplayName
        self.isTrial = isTrial
        self.projectId = projectId
        self.isForbidden = isForbidden
        self.forbiddenReason = forbiddenReason
        self.validationRequired = validationRequired
        self.validationURL = validationURL
        self.validationMessage = validationMessage
        self.lastUpdated = lastUpdated
        self.refreshID = refreshID
        self.groupsFetched = groupsFetched
    }

    public var isTrialTier: Bool {
        if isTrial == true { return true }
        if let disp = tierDisplayName?.lowercased(), disp.contains("trial") { return true }
        if let sub = subscriptionTier?.lowercased(), sub.contains("trial") { return true }
        return false
    }

    public var needsVerification: Bool {
        validationRequired == true || (validationURL != nil && !(validationURL?.isEmpty ?? true))
    }
}

public enum TrayQuotaDisplayMode: String, CaseIterable, Identifiable, Sendable {
    public static let storageKey = "trayQuotaDisplayMode"

    case window5h = "5h"
    case effective = "min"
    case dual = "dual"
    case iconOnly = "off"

    public var id: String { rawValue }

    public var shortLabel: String {
        switch self {
        case .window5h: return "5h"
        case .effective: return "Min"
        case .dual: return "5h/7d"
        case .iconOnly: return "Off"
        }
    }

    public var helpDescription: String {
        switch self {
        case .window5h: return "Menu bar shows active account's 5h window remaining % (click to switch)"
        case .effective: return "Menu bar shows effective remaining % — lowest of 5h & 7d (click to switch)"
        case .dual: return "Menu bar shows both 5h / 7d remaining % (click to switch)"
        case .iconOnly: return "Menu bar shows icon only (click to show remaining %)"
        }
    }

    public var next: TrayQuotaDisplayMode {
        let all = Self.allCases
        guard let idx = all.firstIndex(of: self) else { return .window5h }
        return all[(idx + 1) % all.count]
    }
}

public struct ManagedAccount: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var email: String
    public var name: String?
    public var token: OAuthTokenData
    public var quota: AccountQuota?
    public var lastError: String?
    public var lastErrorAt: Int64? // Unix seconds
    /// Most recent definitive authentication outcome, including successes. Nil in legacy snapshots.
    public var authResultAt: Int64?
    public var disabled: Bool?
    public var createdAt: Int64
    public var lastUsed: Int64

    public init(
        id: String = UUID().uuidString.lowercased(),
        email: String,
        name: String? = nil,
        token: OAuthTokenData,
        quota: AccountQuota? = nil,
        lastError: String? = nil,
        lastErrorAt: Int64? = nil,
        authResultAt: Int64? = nil,
        disabled: Bool? = nil,
        createdAt: Int64 = Int64(Date().timeIntervalSince1970),
        lastUsed: Int64 = Int64(Date().timeIntervalSince1970)
    ) {
        self.id = id
        self.email = email
        self.name = name
        self.token = token
        self.quota = quota
        self.lastError = lastError
        self.lastErrorAt = lastErrorAt
        self.authResultAt = authResultAt
        self.disabled = disabled
        self.createdAt = createdAt
        self.lastUsed = lastUsed
    }

    public var isDisabled: Bool {
        disabled == true
    }

    public var normalizedTier: String? {
        let candidates = [quota?.subscriptionTier, quota?.tierDisplayName]
            .compactMap { $0?.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }
        guard !candidates.isEmpty else { return nil }
        for raw in candidates {
            let lower = raw.lowercased()
            if lower.contains("ultra") { return "ULTRA" }
            if lower.contains("pro") || lower.contains("g1-pro") { return "PRO" }
            if lower.contains("free") { return "FREE" }
        }
        return candidates[0].uppercased()
    }

    public var isTrialSubscription: Bool {
        quota?.isTrialTier ?? false
    }

    public var tierBadgeText: String? {
        guard let tier = normalizedTier else { return nil }
        if isTrialSubscription {
            return "\(tier) · TRIAL"
        }
        return tier
    }

    /// Sort priority: non-trial paid (ULTRA, PRO) -> trial paid -> FREE -> unknown; healthy before errors.
    public var displaySortKey: (Int, Int, String) {
        let tierRank: Int
        switch (normalizedTier, isTrialSubscription) {
        case ("ULTRA", false): tierRank = 0
        case ("PRO", false): tierRank = 1
        case ("ULTRA", true): tierRank = 2
        case ("PRO", true): tierRank = 3
        case ("FREE", _): tierRank = 4
        case (let t?, false) where !t.isEmpty: tierRank = 4
        case (let t?, true) where !t.isEmpty: tierRank = 5
        default: tierRank = 6
        }

        let healthRank: Int
        if let err = lastError, !err.isEmpty {
            healthRank = 2
        } else if quota?.isForbidden == true && quota?.needsVerification != true {
            healthRank = 2
        } else if quota?.needsVerification == true {
            healthRank = 1
        } else {
            healthRank = 0
        }

        // Put hard errors/revoked at the bottom overall, while keeping non-trial before trial among usable accounts.
        let overallBucket = (healthRank == 2) ? (tierRank + 10) : tierRank
        return (overallBucket, healthRank, email.lowercased())
    }

    public static func sortedForDisplay(_ accounts: [ManagedAccount]) -> [ManagedAccount] {
        accounts.sorted { a, b in
            let ka = a.displaySortKey
            let kb = b.displaySortKey
            if ka.0 != kb.0 { return ka.0 < kb.0 }
            if ka.1 != kb.1 { return ka.1 < kb.1 }
            return ka.2.localizedCaseInsensitiveCompare(kb.2) == .orderedAscending
        }
    }

    public enum QuotaObservation: Equatable, Sendable {
        case fresh(Int), stale(Int), unknown
    }

    /// Use the ID of the just-completed fetch (nil on failure). Never infer depletion from a missing family.
    public func quotaObservation(forModelHint modelHint: String? = nil, refreshID: UUID?, now: Date = Date()) -> QuotaObservation {
        guard let quota, !quota.isForbidden, !quota.needsVerification else { return .unknown }
        let current = refreshID != nil && quota.refreshID == refreshID
        let hint = Self.normalizeModelFamily(modelHint ?? "")
        let groups = Self.matchingGroups(quota.quotaGroups, hint: hint)
        let groupValue = groups.flatMap(\.buckets).map { $0.effectivePercentage(now: now) }.min()
        if current, quota.groupsFetched == true, let groupValue { return .fresh(groupValue) }
        let models = Self.matchingModels(quota.models, hint: hint)
        if let value = models.map({ $0.effectivePercentage(now: now) }).max() {
            return current ? .fresh(value) : .stale(value)
        }
        return groupValue.map(QuotaObservation.stale) ?? .unknown
    }

    /// Effective remaining percentage (0..100) for a given model family (`claude`/`gpt`/`3p`, `gemini`, or general).
    public func effectiveQuotaPercentage(forModelHint modelHint: String? = nil, now: Date = Date()) -> Int {
        guard let quota else { return 0 }
        let hint = Self.normalizeModelFamily(modelHint ?? "")
        if hint.contains("orchestrator") {
            let groups = Self.matchingGroups(quota.quotaGroups, hint: hint)
            if let value = groups.flatMap(\.buckets).map({ $0.effectivePercentage(now: now) }).min() { return value }
            return Self.matchingModels(quota.models, hint: hint).map { $0.effectivePercentage(now: now) }.max() ?? 0
        }
        let wantsThirdParty = hint.contains("claude") || hint.contains("opus") || hint.contains("sonnet")
            || hint.contains("haiku") || hint.contains("gpt") || hint.contains("3p")
        let wantsGemini = hint.contains("gemini") || hint.contains("helium") || hint.contains("orchestrator")
            || hint.contains("neon") || hint.contains("carbon") || hint.contains("hydrogen")

        if !quota.quotaGroups.isEmpty {
            let groupMin: (QuotaGroup) -> Int = { group in
                group.buckets.map { $0.effectivePercentage(now: now) }.min() ?? 0
            }
            if !hint.isEmpty {
                let familyTokens = ["neon", "carbon", "helium", "hydrogen", "opus", "sonnet", "haiku", "flash"]
                if let token = familyTokens.first(where: { hint.contains($0) }),
                   let specific = quota.quotaGroups.first(where: { $0.displayName.lowercased().contains(token) }) {
                    return groupMin(specific)
                }
            }
            if wantsThirdParty {
                if let g = quota.quotaGroups.first(where: {
                    let n = $0.displayName.lowercased()
                    return n.contains("claude") || n.contains("gpt") || n.contains("3p")
                }) {
                    return groupMin(g)
                }
                return 0
            }
            if wantsGemini {
                return quota.quotaGroups.first(where: {
                    let n = $0.displayName.lowercased()
                    return n.contains("gemini") || n.contains("helium")
                }).map(groupMin) ?? 0
            }
            // Overall primary quota: prefer Gemini group (or max across groups)
            if let gemini = quota.quotaGroups.first(where: { $0.displayName.lowercased().contains("gemini") }) {
                return groupMin(gemini)
            }
            return quota.quotaGroups.map(groupMin).max() ?? 0
        }

        if !quota.models.isEmpty {
            if !hint.isEmpty {
                if let value = Self.matchingModels(quota.models, hint: hint).map({ $0.effectivePercentage(now: now) }).max() {
                    return value
                }
            }
            if wantsThirdParty {
                let thirdPartyModels = quota.models.filter {
                    let n = $0.name.lowercased()
                    return n.contains("claude") || n.contains("gpt")
                }
                return thirdPartyModels.map { $0.effectivePercentage(now: now) }.max() ?? 0
            }
            if wantsGemini {
                let geminiModels = quota.models.filter {
                    let n = $0.name.lowercased()
                    return n.contains("gemini") || n.contains("helium")
                }
                return geminiModels.map { $0.effectivePercentage(now: now) }.max() ?? 0
            }
            return quota.models.map { $0.effectivePercentage(now: now) }.max() ?? 0
        }
        return 0
    }

    /// Returns `(window5h, weekly7d, effective)` remaining percentages (0..100) for the primary quota group (preferring Gemini).
    public var primaryWindowPercentages: (window5h: Int?, weekly7d: Int?, effective: Int?) {
        primaryWindowPercentages(now: Date())
    }

    public func primaryWindowPercentages(now: Date) -> (window5h: Int?, weekly7d: Int?, effective: Int?) {
        guard let quota, !quota.isForbidden, !quota.needsVerification else { return (nil, nil, nil) }
        if !quota.quotaGroups.isEmpty {
            let primaryGroup = quota.quotaGroups.first(where: { $0.displayName.lowercased().contains("gemini") })
                ?? quota.quotaGroups.first
            guard let group = primaryGroup, !group.buckets.isEmpty else { return (nil, nil, nil) }
            let ordered = group.orderedBuckets
            let bucket7d = ordered.first(where: { $0.shortWindowLabel == "7d" })
            let bucket5h = ordered.first(where: { $0.shortWindowLabel == "5h" })
                ?? (bucket7d == nil ? ordered.first : nil)
            let effective = group.buckets.map { $0.effectivePercentage(now: now) }.min()
            return (bucket5h?.effectivePercentage(now: now), bucket7d?.effectivePercentage(now: now), effective)
        }
        if !quota.models.isEmpty {
            let pct = quota.models.map { $0.effectivePercentage(now: now) }.max()
            return (pct, nil, pct)
        }
        return (nil, nil, nil)
    }

    /// Compact menu bar label text for the macOS tray (e.g. `"84%"`, `"84/67%"`, or `nil` when hidden/unavailable).
    public func trayQuotaText(mode: TrayQuotaDisplayMode = .window5h) -> String? {
        guard mode != .iconOnly else { return nil }
        if let err = lastError, !err.isEmpty { return nil }
        let w = primaryWindowPercentages
        switch mode {
        case .iconOnly:
            return nil
        case .window5h:
            // If the weekly cap is completely exhausted (0%), avoid displaying a misleading 100% 5h window.
            if let w7 = w.weekly7d, w7 == 0 { return "0%" }
            guard let pct = w.window5h ?? w.effective else { return nil }
            return "\(pct)%"
        case .effective:
            guard let pct = w.effective ?? w.window5h else { return nil }
            return "\(pct)%"
        case .dual:
            if let w5 = w.window5h, let w7 = w.weekly7d {
                return "\(w5)/\(w7)%"
            }
            guard let pct = w.window5h ?? w.effective else { return nil }
            return "\(pct)%"
        }
    }

    public var isHealthyForUse: Bool {
        if isDisabled { return false }
        if token.refreshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty { return false }
        if let err = lastError, !err.isEmpty { return false }
        if quota?.isForbidden == true { return false }
        if quota?.needsVerification == true { return false }
        return true
    }

    /// `true` for paid non-trial subscriptions (`PRO` / `ULTRA`), strictly prioritized over Trial and Free tiers.
    public var isPaidNonTrial: Bool {
        !isTrialSubscription && (normalizedTier == "PRO" || normalizedTier == "ULTRA")
    }

    /// Returns `true` if this account is eligible to serve `modelHint` (e.g. excludes Trial/Free accounts
    /// that lack `gemini-4-neon`, `gemini-4-carbon`, `gemini-pro-orchestrator*`, or `claude-*` in their quota catalog).
    public func supportsModel(_ modelHint: String?) -> Bool {
        guard let raw = modelHint?.trimmingCharacters(in: .whitespacesAndNewlines), !raw.isEmpty else {
            return true
        }
        let base = Self.normalizeModelFamily(raw)

        // 1. Trust the account's fetched available models list when populated (disabled models are already stripped).
        if let models = quota?.models, !models.isEmpty {
            return !Self.matchingModels(models, hint: base).isEmpty
        }

        // 2. Fallback when quota.models is not yet populated: Trial and Free accounts do not have paid-only models.
        let requiresPaidNonTrial = base.contains("claude") || base.contains("opus") || base.contains("sonnet")
            || base.contains("haiku") || base.contains("neon") || base.contains("carbon") || base.contains("orchestrator")
        if requiresPaidNonTrial && (isTrialSubscription || normalizedTier == "FREE") {
            return false
        }
        return true
    }

    private static func underlyingFamilies(_ hint: String) -> [String] {
        guard hint.contains("orchestrator") else { return [hint] }
        if hint.contains("neon") { return ["gemini-4-neon"] }
        if hint.contains("carbon") { return ["gemini-4-carbon"] }
        return ["gemini-4-carbon", "gemini-4-neon"]
    }

    private static func matchingModels(_ models: [ModelQuota], hint: String) -> [ModelQuota] {
        let exact = models.filter { normalizeModelFamily($0.name) == hint }
        if !exact.isEmpty { return exact }
        let families = underlyingFamilies(hint)
        return models.filter {
            let name = normalizeModelFamily($0.name)
            if hint.isEmpty || hint == "gemini" { return name.contains("gemini") || name.contains("helium") }
            if ["claude", "gpt", "3p"].contains(hint) {
                return hint == "3p" ? name.contains("claude") || name.contains("gpt") : name.contains(hint)
            }
            return families.contains(name)
        }
    }

    private static func matchingGroups(_ groups: [QuotaGroup], hint: String) -> [QuotaGroup] {
        let tokens = ["neon", "carbon", "helium", "hydrogen", "argon", "opus", "sonnet", "haiku", "flash"]
        let families = underlyingFamilies(hint)
        let requested = tokens.filter { token in families.contains { $0.contains(token) } }
        let specific = groups.filter { group in requested.contains { group.displayName.lowercased().contains($0) } }
        if !specific.isEmpty { return specific }
        let thirdParty = ["claude", "opus", "sonnet", "haiku", "gpt", "3p"].contains { hint.contains($0) }
        let gemini = hint.isEmpty || hint.contains("gemini") || hint.contains("orchestrator") || !requested.isEmpty
        return groups.filter { group in
            let name = group.displayName.lowercased()
            guard !tokens.contains(where: name.contains) else { return false }
            if thirdParty {
                if name.contains("3p") || hint == "3p" { return name.contains("3p") || name.contains("claude") || name.contains("gpt") }
                return name.contains(hint.contains("gpt") ? "gpt" : "claude")
            }
            return gemini && name.contains("gemini")
        }
    }

    private static func normalizeModelFamily(_ raw: String) -> String {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if s.hasPrefix("ag/") {
            s = String(s.dropFirst(3))
        } else if s.hasPrefix("antigravity/") {
            s = String(s.dropFirst("antigravity/".count))
        }
        if let bracket = s.firstIndex(of: "[") {
            s = String(s[..<bracket])
        }
        for suffix in ["-xhigh", "-high", "-medium", "-low", "-disabled"] {
            if s.hasSuffix(suffix) && s.count > suffix.count {
                s = String(s.dropLast(suffix.count))
                break
            }
        }
        if s == "gemini-4-helium" || s == "helium" {
            return "gemini-helium"
        }
        return s
    }
}

// MARK: - Smart Account Rotation

public enum AccountRotation {
    /// Scores a healthy account with strict tier separation so normal paid `ULTRA`/`PRO` accounts
    /// are burned down to 0% before ever touching `Trial` accounts, and `Trial` before `FREE`.
    public static func score(_ account: ManagedAccount, modelHint: String? = nil) -> Int {
        guard account.isHealthyForUse else { return -10_000 }

        let hint = modelHint?.lowercased() ?? ""
        let needsPaidNonTrial = hint.contains("claude") || hint.contains("opus") || hint.contains("sonnet")
            || hint.contains("haiku") || hint.contains("neon") || hint.contains("carbon") || hint.contains("orchestrator")

        let tierScore: Int
        switch (account.normalizedTier, account.isTrialSubscription) {
        case ("ULTRA", false): tierScore = 1200
        case ("PRO", false): tierScore = 1000
        case ("ULTRA", true): tierScore = 450
        case ("PRO", true): tierScore = 400
        case ("FREE", _): tierScore = 0
        default: tierScore = -20
        }

        let now = Date()
        let primaryPct = account.effectiveQuotaPercentage(forModelHint: modelHint, now: now)
        // Secondary Claude bonus on general selection
        let claudeBonus: Int
        if modelHint == nil,
           let groups = account.quota?.quotaGroups,
           let cg = groups.first(where: {
               let n = $0.displayName.lowercased()
               return n.contains("claude") || n.contains("gpt") || n.contains("3p")
           }) {
            claudeBonus = (cg.buckets.map { $0.effectivePercentage(now: now) }.min() ?? 0) / 4 // up to +25
        } else {
            claudeBonus = 0
        }

        var total = tierScore + primaryPct * 2 + claudeBonus

        // Only 0% (completely exhausted) drops below lower tiers; 1..5% paid Pro still beats 100% Trial
        // so normal Pro accounts are burned to zero first, while fuller Pro accounts win over nearly-empty Pro.
        if account.quota != nil {
            if primaryPct == 0 {
                total -= 1500
            } else if primaryPct <= 5 {
                total -= 120
            } else if primaryPct < 15 {
                total -= 40
            }
        }

        // Extra defense-in-depth penalty if a paid-only model is requested on a trial account.
        if needsPaidNonTrial && account.isTrialSubscription {
            total -= 500
        }

        return total
    }

    public static func rankedHealthyAccounts(_ accounts: [ManagedAccount], modelHint: String? = nil) -> [ManagedAccount] {
        accounts
            .filter { $0.isHealthyForUse && $0.supportsModel(modelHint) }
            .sorted { a, b in
                let sa = score(a, modelHint: modelHint)
                let sb = score(b, modelHint: modelHint)
                if sa != sb { return sa > sb }
                return a.email.localizedCaseInsensitiveCompare(b.email) == .orderedAscending
            }
    }

    /// Picks the best replacement from already-ranked healthy candidates (with `> 0%` quota):
    /// strictly exhausts paid non-trial accounts (preferring `>= 5%`, falling back to `1..4%`)
    /// before touching Trial accounts, and Trial before Free.
    public static func pickBestReplacement(
        from ranked: [ManagedAccount],
        modelHint: String? = nil
    ) -> ManagedAccount? {
        let usable = ranked.filter { $0.quota == nil || $0.effectiveQuotaPercentage(forModelHint: modelHint) > 0 }
        let paid = usable.filter(\.isPaidNonTrial)
        if !paid.isEmpty {
            return paid.first(where: { $0.quota == nil || $0.effectiveQuotaPercentage(forModelHint: modelHint) >= 5 })
                ?? paid.first
        }
        let trial = usable.filter(\.isTrialSubscription)
        if !trial.isEmpty {
            return trial.first(where: { $0.quota == nil || $0.effectiveQuotaPercentage(forModelHint: modelHint) >= 5 })
                ?? trial.first
        }
        return usable.first(where: { $0.quota == nil || $0.effectiveQuotaPercentage(forModelHint: modelHint) >= 5 })
            ?? usable.first
    }

    /// Picks the best account to rotate CLI to:
    /// - Always picks the #1 scored healthy account if it differs from the currently active account.
    /// - If the #1 account is already active and still has quota, rotates only within the same tier band
    ///   (never leaves a healthy paid Pro/Ultra for Trial/Free while paid quota remains).
    public static func pickNextForRotation(
        accounts: [ManagedAccount],
        currentRefreshToken: String?,
        modelHint: String? = nil
    ) -> ManagedAccount? {
        let ranked = rankedHealthyAccounts(accounts, modelHint: modelHint).filter {
            $0.quota == nil || $0.effectiveQuotaPercentage(forModelHint: modelHint) > 0
        }
        guard let top = ranked.first else { return nil }
        if let cur = currentRefreshToken, !cur.isEmpty, top.token.refreshToken == cur {
            let alternatives = ranked.dropFirst().filter { candidate in
                if top.isPaidNonTrial { return candidate.isPaidNonTrial }
                if top.isTrialSubscription { return candidate.isTrialSubscription }
                return true
            }
            return alternatives.first { $0.quota == nil || $0.effectiveQuotaPercentage(forModelHint: modelHint) >= 10 }
                ?? alternatives.first ?? top
        }
        return top
    }
}

public struct AccountsDatabase: Codable, Equatable, Sendable {
    public var version: Int
    public var accounts: [ManagedAccount]

    static func safeIdentifier(_ value: String) -> Bool {
        value.rangeOfCharacter(from: CharacterSet.controlCharacters.union(.newlines)) == nil
    }

    func validateIdentities() throws {
        var ids = Set<String>()
        for account in accounts {
            let id = account.id.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !id.isEmpty, ids.insert(id).inserted, Self.safeIdentifier(account.id), Self.safeIdentifier(account.email) else {
                throw DecodingError.dataCorrupted(.init(codingPath: [CodingKeys.accounts],
                    debugDescription: "Duplicate or blank account ID, or control character in account identity"))
            }
        }
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        accounts = try c.decode([ManagedAccount].self, forKey: .accounts)
        try validateIdentities()
    }

    public init(version: Int = 1, accounts: [ManagedAccount] = []) {
        self.version = version
        self.accounts = accounts
    }
}

// MARK: - Formatting Helpers

public enum QuotaFormatting {
    public static func parseISO8601(_ value: String) -> Date? {
        if value.isEmpty { return nil }
        let f1 = ISO8601DateFormatter()
        f1.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        if let d = f1.date(from: value) { return d }
        let f2 = ISO8601DateFormatter()
        f2.formatOptions = [.withInternetDateTime]
        return f2.date(from: value)
    }

    public static func formatResetCountdown(_ resetTime: String, now: Date = Date()) -> String {
        guard let target = parseISO8601(resetTime) else { return "" }
        let seconds = Int(target.timeIntervalSince(now))
        if seconds <= 0 { return "Ready" }
        let days = seconds / 86400
        let hours = (seconds % 86400) / 3600
        let mins = (seconds % 3600) / 60
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(mins)m" }
        return "\(max(1, mins))m"
    }

    public static func formatRelativeUpdated(_ timestamp: Int64, now: Date = Date()) -> String {
        guard timestamp > 0 else { return "" }
        let elapsed = max(0, Int(now.timeIntervalSince1970) - Int(timestamp))
        if elapsed < 5 { return "just now" }
        if elapsed < 60 { return "\(elapsed)s ago" }
        let mins = elapsed / 60
        if mins < 60 { return "\(mins)m ago" }
        let hours = mins / 60
        if hours < 24 { return "\(hours)h ago" }
        let days = hours / 24
        return "\(days)d ago"
    }
}

// MARK: - Logs

public enum LogLevel: Sendable {
    case info
    case step
    case success
    case warning
    case error
}

public struct LogEntry: Identifiable, Sendable {
    public let id = UUID()
    public let timestamp: Date
    public let level: LogLevel
    public let message: String

    public init(timestamp: Date = Date(), level: LogLevel, message: String) {
        self.timestamp = timestamp
        self.level = level
        self.message = message
    }
}
