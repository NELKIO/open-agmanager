import Darwin
import Foundation

public enum AGYPoolError: LocalizedError, Equatable, Sendable {
    case accountNotFound(String)
    case ambiguousAccount(String, [String])
    case noEligibleAccount(String)
    case unsupportedModel(email: String, caps: String, model: String)
    case accountUnhealthy(email: String, reason: String)

    public var errorDescription: String? {
        terminalSafe(message)
    }

    private var message: String {
        switch self {
        case .accountNotFound(let q):
            return "Account not found: '\(q)' (run `agy-pool ls` to list accounts)"
        case .ambiguousAccount(let q, let matches):
            return "Ambiguous account '\(q)': matches \(matches.joined(separator: ", "))"
        case .noEligibleAccount(let reason):
            return "No eligible account available: \(reason)"
        case .unsupportedModel(let email, let caps, let model):
            return "\(email) [\(caps)] does not support '\(model)'"
        case .accountUnhealthy(let email, let reason):
            return "\(email) is unavailable (\(reason))"
        }
    }
}

/// Only apply to data, never to the wrapper's own escape sequences.
public func terminalSafe(_ text: String) -> String {
    let plain = CLIQuotaErrorClassifier.stripANSI(text)
    return String(plain.unicodeScalars.filter {
        !CharacterSet.controlCharacters.contains($0) && !CharacterSet.newlines.contains($0)
    })
}

/// Compact, token-efficient account quota & capability formatter for AI agents (`agy-pool ls`).
public enum AGYPoolFormatter {
    /// Returns a compact capability label (`neon+hydro+claude`, `neon+hydro`, `hydro-only`, `claude-only`, or `none`)
    /// so an agent can immediately tell whether an account has only Hydrogen (Trial/Free) or Neon + Hydrogen (+ Claude).
    public static func capabilityTag(for account: ManagedAccount) -> String {
        guard let quota = account.quota else {
            return account.isPaidNonTrial ? "neon+hydro+claude" : "unknown"
        }
        if quota.isForbidden || quota.needsVerification {
            return "none"
        }

        let modelNames = quota.models.map { $0.name.lowercased() }
        let groupTexts = quota.quotaGroups.map { "\($0.displayName) \($0.description ?? "")".lowercased() }

        var hasNeon = modelNames.contains(where: { $0.contains("neon") || $0.contains("carbon") })
            || groupTexts.contains(where: { $0.contains("neon") || $0.contains("carbon") })
        var hasHelium = modelNames.contains(where: { $0.contains("helium") })
            || groupTexts.contains(where: { $0.contains("helium") })
        var hasHydro = modelNames.contains(where: { $0.contains("hydrogen") })
            || groupTexts.contains(where: { $0.contains("hydrogen") || $0.contains("gemini") })
        var hasClaude = modelNames.contains(where: { $0.contains("claude") || $0.contains("opus") || $0.contains("sonnet") })
            || groupTexts.contains(where: { $0.contains("claude") || $0.contains("3p") })

        // Fallback when Google omits exhausted models from `models[]` while tier metadata is known
        if !hasNeon && !hasHelium && !hasHydro && !hasClaude {
            if account.isPaidNonTrial {
                hasNeon = true
                hasHelium = true
                hasHydro = true
                hasClaude = true
            } else if account.isTrialSubscription || account.normalizedTier == "FREE" {
                hasHelium = true
                hasHydro = true
            }
        }
        // Trial / Free subscriptions never get paid Neon/Claude even if a generic Gemini group exists
        if account.isTrialSubscription || account.normalizedTier == "FREE" {
            if !modelNames.contains(where: { $0.contains("neon") }) {
                hasNeon = false
            }
            if !modelNames.contains(where: { $0.contains("claude") }) {
                hasClaude = false
            }
        }

        if hasNeon && hasClaude { return "neon+helium+claude" }
        if hasNeon && (hasHelium || hasHydro) { return "neon+helium" }
        if hasNeon { return "neon" }
        if (hasHelium || hasHydro) && hasClaude { return "helium+claude" }
        if hasHelium { return "helium-only" }
        if hasHydro { return "hydro-only" }
        if hasClaude { return "claude-only" }
        return "none"
    }

    public static func shortTier(for account: ManagedAccount) -> String {
        switch (account.normalizedTier, account.isTrialSubscription) {
        case ("ULTRA", false): return "ultra"
        case ("ULTRA", true): return "ultra-trial"
        case ("PRO", false): return "pro"
        case ("PRO", true): return "trial"
        case ("FREE", _): return "free"
        case (let t?, true) where !t.isEmpty: return "\(t.lowercased())-trial"
        case (let t?, false) where !t.isEmpty: return t.lowercased()
        default: return "?"
        }
    }

    public static func shortStatus(for account: ManagedAccount, isActive: Bool = false) -> String {
        let base: String
        if account.isDisabled {
            base = "off"
        } else if account.quota?.needsVerification == true {
            base = "verify"
        } else if account.quota?.isForbidden == true {
            base = "403"
        } else if let err = account.lastError, !err.isEmpty {
            base = "err"
        } else if account.token.refreshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            base = "no-token"
        } else {
            base = "ok"
        }
        return isActive ? "\(base)*" : base
    }

    /// Formats a quota group (`Gemini` or `Claude`) as compact `5h/7d%` (e.g. `91/16%`, `100/0%(1d17h)`, or `-`).
    public static func formatGroupQuota(_ group: QuotaGroup?, fallbackPct: Int? = nil, now: Date = Date()) -> String {
        if let group, !group.buckets.isEmpty {
            let ordered = group.orderedBuckets
            let b5 = ordered.first(where: { $0.shortWindowLabel == "5h" })
            let b7 = ordered.first(where: { $0.shortWindowLabel == "7d" })

            func fmtBucket(_ b: QuotaBucket) -> String {
                let percentage = b.effectivePercentage(now: now)
                if percentage == 0 {
                    let reset = QuotaFormatting.formatResetCountdown(b.resetTime, now: now)
                    if !reset.isEmpty && reset != "Ready" {
                        return "0(\(reset.replacingOccurrences(of: " ", with: "")))"
                    }
                }
                return "\(percentage)"
            }

            if let b5, let b7 {
                return "\(fmtBucket(b5))/\(fmtBucket(b7))%"
            }
            if let only = ordered.first {
                return "\(fmtBucket(only))%"
            }
        }
        if let pct = fallbackPct {
            return "\(pct)%"
        }
        return "-"
    }

    /// Renders all accounts in display-sorted order using minimal plain text (~18–22 tokens per account).
    public static func formatCompactTable(
        accounts: [ManagedAccount],
        activeEmail: String? = nil,
        activeLeaseCounts: [String: Int] = [:],
        now: Date = Date()
    ) -> String {
        let sorted = ManagedAccount.sortedForDisplay(accounts)
        guard !sorted.isEmpty else {
            return "# no accounts in Open AGManager"
        }
        var lines: [String] = ["# email | tier | caps | G(5h/7d) | C(5h/7d) | st"]
        for (idx, acc) in sorted.enumerated() {
            let isActive = activeEmail.map { $0.caseInsensitiveCompare(acc.email) == .orderedSame } ?? false
            let tier = shortTier(for: acc)
            let caps = capabilityTag(for: acc)
            let blocked = (acc.quota?.isForbidden == true || acc.quota?.needsVerification == true)
            let geminiGroup = blocked ? nil : acc.quota?.quotaGroups.first(where: { $0.displayName.lowercased().contains("gemini") })
            let claudeGroup = blocked ? nil : acc.quota?.quotaGroups.first(where: {
                let n = $0.displayName.lowercased()
                return n.contains("claude") || n.contains("gpt") || n.contains("3p")
            })
            let geminiFallback: Int? = (!blocked && geminiGroup == nil)
                ? acc.quota?.models.filter { $0.name.lowercased().contains("gemini") }.map { $0.effectivePercentage(now: now) }.max()
                : nil
            let claudeFallback: Int? = (!blocked && claudeGroup == nil)
                ? acc.quota?.models.filter {
                    let n = $0.name.lowercased()
                    return n.contains("claude") || n.contains("opus") || n.contains("sonnet")
                }.map { $0.effectivePercentage(now: now) }.max()
                : nil
            let gStr = formatGroupQuota(geminiGroup, fallbackPct: geminiFallback, now: now)
            let cStr = formatGroupQuota(claudeGroup, fallbackPct: claudeFallback, now: now)
            let baseSt = shortStatus(for: acc, isActive: isActive)
            let runs = activeLeaseCounts[acc.id] ?? 0
            let st = runs > 0 ? "\(baseSt)(\(runs)run)" : baseSt
            lines.append(terminalSafe("\(idx + 1) \(acc.email) | \(tier) | \(caps) | \(gStr) | \(cStr) | \(st)"))
        }
        return lines.joined(separator: "\n")
    }
}

/// PID-tracked in-flight session lease for spreading parallel `agy-pool run auto|pro|trial` calls across accounts.
public struct AGYPoolLease: Codable, Equatable, Sendable {
    public let pid: Int32
    public let accountId: String
    public let startedAt: Int64

    public let startSeconds: UInt64?
    public let startMicroseconds: UInt64?

    public init(pid: Int32, accountId: String, startedAt: Int64, startSeconds: UInt64? = nil, startMicroseconds: UInt64? = nil) {
        self.startSeconds = startSeconds
        self.startMicroseconds = startMicroseconds
        self.pid = pid
        self.accountId = accountId
        self.startedAt = startedAt
    }
}

public enum AGYPoolLeaseStore {
    public static var defaultFileURL: URL {
        SystemOps.appSupportDirectory.appendingPathComponent("pool_leases.json")
    }

    private static func processInfo(_ pid: Int32) -> proc_bsdinfo? {
        var info = proc_bsdinfo()
        let size = Int32(MemoryLayout<proc_bsdinfo>.size)
        guard proc_pidinfo(pid, PROC_PIDTBSDINFO, 0, &info, size) == size else { return nil }
        return info
    }

    public static func defaultIsProcessAlive(_ pid: Int32) -> Bool {
        guard pid > 1, kill(pid, 0) == 0, let info = processInfo(pid) else { return false }
        return info.pbi_status != 5 // SZOMB
    }

    private static func read(_ url: URL) throws -> [AGYPoolLease] {
        var st = stat()
        guard lstat(url.path, &st) == 0 else {
            if errno == ENOENT { return [] }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard st.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EINVAL) }
        let entries = try JSONDecoder().decode([AGYPoolLease].self, from: Data(contentsOf: url))
        guard entries.allSatisfy({
            $0.pid > 1 && !$0.accountId.isEmpty && ($0.startSeconds == nil) == ($0.startMicroseconds == nil)
                && ($0.startMicroseconds ?? 0) < 1_000_000
        }), Set(entries.map(\.pid)).count == entries.count else { throw POSIXError(.EINVAL) }
        return entries
    }

    private static func save(_ leases: [AGYPoolLease], to url: URL) throws {
        try SystemOps.atomicReplace(path: url.path, data: JSONEncoder().encode(leases), mode: 0o600)
    }

    public static func loadLiveLeases(from url: URL = defaultFileURL) throws -> [AGYPoolLease] {
        try read(url).filter { lease in
            guard let info = processInfo(lease.pid) else {
                if kill(lease.pid, 0) < 0 && errno == ESRCH { return false }
                throw POSIXError(.EACCES)
            }
            guard info.pbi_status != 5 else { return false }
            // A live legacy PID without a start identity is ambiguous. Wait for it to exit.
            guard let sec = lease.startSeconds, let usec = lease.startMicroseconds, usec < 1_000_000 else {
                throw POSIXError(.EBUSY)
            }
            return info.pbi_start_tvsec == sec && info.pbi_start_tvusec == usec
        }
    }

    public static func activeCounts(from url: URL = defaultFileURL) throws -> [String: Int] {
        try Dictionary(grouping: loadLiveLeases(from: url), by: \.accountId).mapValues(\.count)
    }

    /// Mutations are serialized by the caller's credential lock.
    public static func register(pid: Int32, accountId: String, in url: URL = defaultFileURL) throws {
        guard pid > 1, !accountId.isEmpty, let info = processInfo(pid), info.pbi_status != 5 else { throw POSIXError(.ESRCH) }
        var live = try loadLiveLeases(from: url).filter { $0.pid != pid }
        live.append(AGYPoolLease(pid: pid, accountId: accountId, startedAt: Int64(Date().timeIntervalSince1970),
                                 startSeconds: info.pbi_start_tvsec, startMicroseconds: info.pbi_start_tvusec))
        try save(live, to: url)
    }

    public static func unregister(pid: Int32, in url: URL = defaultFileURL) throws {
        try save(loadLiveLeases(from: url).filter { $0.pid != pid }, to: url)
    }

    // Compatibility for callers injecting a synthetic clock and process table, never used for real launches.
    @discardableResult static func register(pid: Int32, accountId: String, in url: URL, now: Int64,
                                           isAlive: (Int32) -> Bool) -> Result<Void, Error> {
        Result {
            var live = try read(url).filter { $0.pid != pid && isAlive($0.pid) }
            if isAlive(pid) { live.append(AGYPoolLease(pid: pid, accountId: accountId, startedAt: now)) }
            try save(live, to: url)
        }
    }

    @discardableResult static func unregister(pid: Int32, in url: URL, now: Int64,
                                             isAlive: (Int32) -> Bool) -> Result<Void, Error> {
        Result { try save(read(url).filter { $0.pid != pid && isAlive($0.pid) }, to: url) }
    }

    static func activeCounts(from url: URL, now: Int64, isAlive: (Int32) -> Bool) -> [String: Int] {
        do { return try Dictionary(grouping: read(url).filter { isAlive($0.pid) }, by: \.accountId).mapValues(\.count) }
        catch {
            // Legacy nonthrowing test seam only. Never used by a production selector.
            fputs("agy-pool: unreadable synthetic lease table\n", stderr)
            return [:]
        }
    }
}

public extension AccountStore {
    /// CLI supervisors cannot wait indefinitely on a suspended account writer while holding
    /// the credential lock or a raw terminal. Use the same lock inode and checked decoder.
    func loadForCLI(isCancelled: @escaping () -> Bool) throws -> AccountsDatabase {
        let lock = try StoreLock(fileURL, timeout: 3, isCancelled: isCancelled)
        defer { withExtendedLifetime(lock) {} }
        var st = stat()
        guard lstat(fileURL.path, &st) == 0 else {
            if errno == ENOENT { return AccountsDatabase() }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard st.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EINVAL) }
        return try JSONDecoder().decode(AccountsDatabase.self, from: Data(contentsOf: fileURL))
    }
}

/// Synchronous CLI callers need a bounded wait, not a task group that waits for the slowest account.
public enum AGYPoolRefresh {
    private final class Results: @unchecked Sendable {
        private let lock = NSLock()
        private var completed: [ManagedAccount] = []

        func append(_ account: ManagedAccount) { lock.withLock { completed.append(account) } }
        func snapshot() -> [ManagedAccount] { lock.withLock { completed } }
    }

    /// Commit each OAuth response before doing anything else (including retrying quota).
    public static func refreshToken(_ account: ManagedAccount, store: AccountStore, forced: Bool = false) async throws -> ManagedAccount {
        try Task.checkCancellation()
        let original = account.token
        let token = try await GoogleAPIClient.refreshAccessToken(refreshToken: original.refreshToken)
        let result = try store.updateTokenChecked(accountId: account.id, email: account.email, token: token,
                                                 expectedRefreshToken: original.refreshToken,
                                                 expectedAccessToken: forced && original.refreshToken == token.refreshToken ? original.accessToken : nil)
        guard result.committedTokenIDs.contains(account.id),
              let saved = result.database.accounts.first(where: { $0.id == account.id }),
              !saved.token.isExpiredOrExpiringSoon else { throw POSIXError(.ESTALE) }
        return saved
    }

    public static func probe(_ account: ManagedAccount, store: AccountStore) async throws -> ManagedAccount {
        var current = account
        if current.token.isExpiredOrExpiringSoon { current = try await refreshToken(current, store: store) }
        try Task.checkCancellation()
        let quota: AccountQuota
        do {
            quota = try await GoogleAPIClient.fetchQuota(accessToken: current.token.accessToken, preserving: current.quota)
        } catch GoogleAPIError.unauthorized {
            current = try await refreshToken(current, store: store, forced: true)
            try Task.checkCancellation()
            quota = try await GoogleAPIClient.fetchQuota(accessToken: current.token.accessToken, preserving: current.quota)
        }
        current.quota = quota
        current.lastError = quota.isForbidden && !quota.needsVerification ? (quota.forbiddenReason ?? "Forbidden (403)") : nil
        current.authResultAt = Int64(Date().timeIntervalSince1970)
        current.lastErrorAt = current.lastError == nil ? nil : current.authResultAt
        let result = try store.mergeExistingChecked([current], expectedRefreshTokens: [current.id: current.token.refreshToken])
        guard result.committedTokenIDs.contains(current.id),
              let saved = result.database.accounts.first(where: { $0.id == current.id }),
              saved.quota?.refreshID == quota.refreshID else { throw POSIXError(.ESTALE) }
        return saved
    }

    public static func collect(
        _ accounts: [ManagedAccount],
        timeout: TimeInterval,
        isCancelled: () -> Bool = { false },
        refresh: @escaping @Sendable (ManagedAccount) async -> ManagedAccount?
    ) -> [ManagedAccount] {
        guard !accounts.isEmpty, !isCancelled() else { return [] }
        let results = Results()
        let done = DispatchSemaphore(value: 0)
        let task = Task.detached(priority: .userInitiated) {
            defer { done.signal() }
            await withTaskGroup(of: Void.self) { group in
                for account in accounts {
                    group.addTask {
                        guard !Task.isCancelled, let updated = await refresh(account), !Task.isCancelled else { return }
                        results.append(updated)
                    }
                }
            }
        }
        let deadline = DispatchTime.now() + timeout
        while done.wait(timeout: min(deadline, .now() + .milliseconds(40))) == .timedOut {
            if isCancelled() || DispatchTime.now() >= deadline { task.cancel(); break }
        }
        return results.snapshot()
    }
}

/// Account picker & model alias normalizer for `agy-pool`.
public enum AGYPoolSelector {
    /// Resolves short aliases (`neon`, `neon-xhigh`, `hydro`, `carbon`, `opus`, `sonnet`) into real `agy --model` IDs.
    /// If `effort` is explicitly provided alongside a suffixed family ID (e.g. `gemini-4-neon-high` + `xhigh`),
    /// updates the suffix cleanly.
    public static func normalizeModelID(_ raw: String, effort: String? = nil) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        var lower = trimmed.lowercased()
        if lower.hasPrefix("ag/") {
            lower = String(lower.dropFirst(3))
        } else if lower.hasPrefix("antigravity/") {
            lower = String(lower.dropFirst("antigravity/".count))
        }

        let baseResolved: String
        switch lower {
        case "neon", "gemini-4-neon": baseResolved = "gemini-4-neon-high"
        case "neon-low": baseResolved = "gemini-4-neon-low"
        case "neon-medium", "neon-med": baseResolved = "gemini-4-neon-medium"
        case "neon-high": baseResolved = "gemini-4-neon-high"
        case "neon-xhigh", "neon-max": baseResolved = "gemini-4-neon-xhigh"

        case "helium", "gemini-helium", "gemini-4-helium": baseResolved = "gemini-helium-xhigh"
        case "helium-low", "gemini-4-helium-low": baseResolved = "gemini-helium-low"
        case "helium-medium", "helium-med", "gemini-4-helium-medium": baseResolved = "gemini-helium-medium"
        case "helium-high", "gemini-4-helium-high": baseResolved = "gemini-helium-high"
        case "helium-xhigh", "helium-max", "gemini-4-helium-xhigh": baseResolved = "gemini-helium-xhigh"

        case "hydro", "hydrogen", "gemini-4-hydrogen": baseResolved = "gemini-4-hydrogen-high"
        case "hydro-low", "hydrogen-low": baseResolved = "gemini-4-hydrogen-low"
        case "hydro-medium", "hydro-med", "hydrogen-medium": baseResolved = "gemini-4-hydrogen-medium"
        case "hydro-high", "hydrogen-high": baseResolved = "gemini-4-hydrogen-high"
        case "hydro-xhigh", "hydro-max", "hydrogen-xhigh": baseResolved = "gemini-4-hydrogen-xhigh"

        case "carbon", "gemini-4-carbon": baseResolved = "gemini-4-carbon-high"
        case "carbon-low": baseResolved = "gemini-4-carbon-low"
        case "carbon-medium", "carbon-med": baseResolved = "gemini-4-carbon-medium"
        case "carbon-high": baseResolved = "gemini-4-carbon-high"

        case "opus", "claude-opus-5-5": baseResolved = "claude-opus-5-5-high"
        case "opus-low": baseResolved = "claude-opus-5-5-low"
        case "opus-medium", "opus-med": baseResolved = "claude-opus-5-5-medium"
        case "opus-high": baseResolved = "claude-opus-5-5-high"

        case "sonnet", "claude-sonnet-5-5": baseResolved = "claude-sonnet-5-5-high"
        case "sonnet-low": baseResolved = "claude-sonnet-5-5-low"
        case "sonnet-medium", "sonnet-med": baseResolved = "claude-sonnet-5-5-medium"
        case "sonnet-high": baseResolved = "claude-sonnet-5-5-high"

        case "orchestrator", "orchestrator-carbon":
            return "gemini-pro-orchestrator"
        case "orchestrator-neon":
            return "gemini-pro-orchestrator-neon"
        case "orchestrator-argon":
            return "gemini-pro-orchestrator-argon"
        default:
            baseResolved = (lower.hasPrefix("gemini-4-neon-") || lower.hasPrefix("gemini-helium-")
                || lower.hasPrefix("gemini-4-hydrogen-") || lower.hasPrefix("gemini-4-carbon-")
                || lower.hasPrefix("claude-opus-5-5-") || lower.hasPrefix("claude-sonnet-5-5-")) ? lower : trimmed
        }

        guard let eff = effort?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
              !eff.isEmpty else {
            return baseResolved
        }

        let families: [(prefix: String, supportsXHigh: Bool)] = [
            ("gemini-4-neon", true),
            ("gemini-helium", true),
            ("gemini-4-hydrogen", true),
            ("gemini-4-carbon", false),
            ("claude-opus-5-5", false),
            ("claude-sonnet-5-5", false)
        ]
        let lowerResolved = baseResolved.lowercased()
        for fam in families where lowerResolved == fam.prefix || lowerResolved.hasPrefix("\(fam.prefix)-") {
            switch eff {
            case "none", "minimal", "low": return "\(fam.prefix)-low"
            case "medium", "med": return "\(fam.prefix)-medium"
            case "high": return "\(fam.prefix)-high"
            case "xhigh", "max", "ultra", "persistent": return "\(fam.prefix)-\(fam.supportsXHigh ? "xhigh" : "high")"
            default: return baseResolved
            }
        }
        return baseResolved
    }

    /// Translates `agy-pool run <acct> ...` flags into clean arguments for real `agy`, expanding `-m` / short aliases
    /// and folding `--effort` into suffixed model IDs while never stealing values belonging to `agy`'s own valued flags
    /// (such as `-p "-q"` or `-p "-m foo"`).
    public static func prepareAgyArguments(from rawArgs: [String]) -> (modelHint: String?, agyArgs: [String], quietMeta: Bool) {
        var quietMeta = false
        var explicitModel: String? = nil
        var explicitEffort: String? = nil
        var passthrough: [String] = []

        // Valued `agy` flags whose next argument must be forwarded verbatim and never parsed as an `agy-pool` flag
        let passthroughValuedFlags = CLIWrapperArgBuilder.valuedFlags.subtracting(["--model", "--effort"])

        var i = 0
        while i < rawArgs.count {
            let a = rawArgs[i]
            if a == "--" {
                passthrough.append(contentsOf: rawArgs[i...])
                break
            }
            if a == "--quiet" || a == "-q" {
                quietMeta = true
                i += 1
                continue
            }
            if a == "-m" || a == "--model" {
                if i + 1 < rawArgs.count {
                    explicitModel = rawArgs[i + 1]
                    i += 2
                    continue
                }
            }
            if a.hasPrefix("--model=") {
                explicitModel = String(a.dropFirst("--model=".count))
                i += 1
                continue
            }
            if a.hasPrefix("-m=") {
                explicitModel = String(a.dropFirst("-m=".count))
                i += 1
                continue
            }
            if a == "--effort" {
                if i + 1 < rawArgs.count {
                    explicitEffort = rawArgs[i + 1]
                    i += 2
                    continue
                }
            }
            if a.hasPrefix("--effort=") {
                explicitEffort = String(a.dropFirst("--effort=".count))
                i += 1
                continue
            }
            if passthroughValuedFlags.contains(a) {
                passthrough.append(a)
                if i + 1 < rawArgs.count {
                    passthrough.append(rawArgs[i + 1])
                    i += 2
                } else {
                    i += 1
                }
                continue
            }
            passthrough.append(a)
            i += 1
        }

        var finalArgs: [String] = []
        var resolvedModel: String? = nil
        if let m = explicitModel {
            let norm = normalizeModelID(m, effort: explicitEffort)
            resolvedModel = norm
            finalArgs.append("--model")
            finalArgs.append(norm)
            let lowerNorm = norm.lowercased()
            let hasEffortSuffix = lowerNorm.hasSuffix("-low") || lowerNorm.hasSuffix("-medium")
                || lowerNorm.hasSuffix("-high") || lowerNorm.hasSuffix("-xhigh")
            if let eff = explicitEffort, !eff.isEmpty, !hasEffortSuffix, !lowerNorm.contains("orchestrator") {
                finalArgs.append("--effort")
                finalArgs.append(eff)
            }
        } else if let eff = explicitEffort, !eff.isEmpty {
            finalArgs.append("--effort")
            finalArgs.append(eff)
        }
        finalArgs.append(contentsOf: passthrough)
        return (resolvedModel, finalArgs, quietMeta)
    }

    /// Resolves an account selector (`auto`, `pro`, `trial`, `auto:pro`, `auto:trial`, 1-based index from `agy-pool ls`,
    /// exact email, or unique case-insensitive prefix/substring) and validates model eligibility.
    /// When `activeLeaseCounts` is provided, `auto`/`pro`/`trial` automatically spreads concurrent sessions across
    /// idle accounts with remaining quota before stacking on already-busy accounts.
    public static func selectAccount(
        selector: String,
        from accounts: [ManagedAccount],
        modelHint: String? = nil,
        activeLeaseCounts: [String: Int] = [:]
    ) -> Result<ManagedAccount, AGYPoolError> {
        let sorted = ManagedAccount.sortedForDisplay(accounts)
        let q = selector.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = q.lowercased()
        guard !lower.isEmpty else { return .failure(.accountNotFound(selector)) }

        if lower == "auto" || lower == "pro" || lower == "auto:pro" || lower == "trial" || lower == "auto:trial" {
            let pool: [ManagedAccount]
            if lower == "pro" || lower == "auto:pro" {
                pool = sorted.filter(\.isPaidNonTrial)
            } else if lower == "trial" || lower == "auto:trial" {
                pool = sorted.filter(\.isTrialSubscription)
            } else {
                pool = sorted
            }

            func tierBand(_ acc: ManagedAccount) -> Int {
                if acc.isPaidNonTrial { return 2 }
                if acc.isTrialSubscription { return 1 }
                return 0
            }

            let ranked = AccountRotation.rankedHealthyAccounts(pool, modelHint: modelHint)
            let available = ranked.filter { $0.effectiveQuotaPercentage(forModelHint: modelHint) > 0 }
            // A newly imported account may not have a quota snapshot yet. Never treat a known zero as unknown.
            let candidates = available.isEmpty ? ranked.filter { $0.quota == nil } : available
            let spread = candidates.sorted { a, b in
                let ta = tierBand(a), tb = tierBand(b)
                if ta != tb { return ta > tb }
                let la = activeLeaseCounts[a.id, default: 0]
                let lb = activeLeaseCounts[b.id, default: 0]
                if la != lb { return la < lb }
                let sa = AccountRotation.score(a, modelHint: modelHint)
                let sb = AccountRotation.score(b, modelHint: modelHint)
                if sa != sb { return sa > sb }
                return a.email.localizedCaseInsensitiveCompare(b.email) == .orderedAscending
            }
            guard let picked = spread.first else {
                let targetDesc = modelHint.map { "for \($0)" } ?? "with remaining quota"
                return .failure(.noEligibleAccount("no healthy \(lower) account \(targetDesc)"))
            }
            return .success(picked)
        }

        // 1-based numeric index matching `agy-pool ls`
        let chosen: ManagedAccount
        if q.allSatisfy(\.isNumber) {
            guard let idx = Int(q), idx >= 1, idx <= sorted.count else { return .failure(.accountNotFound(q)) }
            chosen = sorted[idx - 1]
        } else if let exact = sorted.first(where: { $0.email.caseInsensitiveCompare(q) == .orderedSame }) {
            chosen = exact
        } else {
            let prefixMatches = sorted.filter { $0.email.lowercased().hasPrefix(lower) }
            if prefixMatches.count == 1 {
                chosen = prefixMatches[0]
            } else if prefixMatches.count > 1 {
                return .failure(.ambiguousAccount(q, prefixMatches.map(\.email)))
            } else {
                let subMatches = sorted.filter { $0.email.lowercased().contains(lower) }
                if subMatches.count == 1 {
                    chosen = subMatches[0]
                } else if subMatches.count > 1 {
                    return .failure(.ambiguousAccount(q, subMatches.map(\.email)))
                } else {
                    return .failure(.accountNotFound(q))
                }
            }
        }

        return validate(chosen, modelHint: modelHint)
    }

    public static func validate(_ chosen: ManagedAccount, modelHint: String?) -> Result<ManagedAccount, AGYPoolError> {
        if chosen.isDisabled {
            return .failure(.accountUnhealthy(email: chosen.email, reason: "disabled in Open AGManager"))
        }
        if chosen.quota?.needsVerification == true {
            return .failure(.accountUnhealthy(email: chosen.email, reason: "verification required"))
        }
        if chosen.quota?.isForbidden == true {
            return .failure(.accountUnhealthy(email: chosen.email, reason: "forbidden (403)"))
        }
        if chosen.token.refreshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .failure(.accountUnhealthy(email: chosen.email, reason: "missing refresh token"))
        }
        if let modelHint, !modelHint.isEmpty, !accountSupportsModel(chosen, modelHint: modelHint) {
            return .failure(.unsupportedModel(
                email: chosen.email,
                caps: AGYPoolFormatter.capabilityTag(for: chosen),
                model: modelHint
            ))
        }
        return .success(chosen)
    }

    private static func accountSupportsModel(_ account: ManagedAccount, modelHint: String) -> Bool {
        if account.supportsModel(modelHint) { return true }
        // Handle paid Pro accounts whose Gemini 7d quota hit 0% (Google temporarily drops Gemini models from `models[]`
        // while `quotaGroups` still lists Gemini 4 Neon/Carbon/Hydrogen). Let the caller see real 429 or check caps.
        let lower = modelHint.lowercased()
        let isGemini = lower.contains("gemini") || lower.contains("neon") || lower.contains("carbon") || lower.contains("helium") || lower.contains("hydrogen")
        if isGemini && account.isPaidNonTrial {
            if let q = account.quota, q.quotaGroups.contains(where: { $0.displayName.lowercased().contains("gemini") }) {
                return true
            }
        }
        let isClaude = lower.contains("claude") || lower.contains("opus") || lower.contains("sonnet") || lower.contains("haiku")
        if isClaude && account.isPaidNonTrial {
            if let q = account.quota, q.quotaGroups.contains(where: {
                let n = $0.displayName.lowercased()
                return n.contains("claude") || n.contains("gpt") || n.contains("3p")
            }) {
                return true
            }
        }
        return false
    }
}
