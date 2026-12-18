import Foundation

public enum AGYPoolError: LocalizedError, Equatable, Sendable {
    case accountNotFound(String)
    case ambiguousAccount(String, [String])
    case noEligibleAccount(String)
    case unsupportedModel(email: String, caps: String, model: String)
    case accountUnhealthy(email: String, reason: String)

    public var errorDescription: String? {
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
        var hasHydro = modelNames.contains(where: { $0.contains("hydrogen") })
            || groupTexts.contains(where: { $0.contains("hydrogen") || $0.contains("gemini") })
        var hasClaude = modelNames.contains(where: { $0.contains("claude") || $0.contains("opus") || $0.contains("sonnet") })
            || groupTexts.contains(where: { $0.contains("claude") || $0.contains("3p") })

        // Fallback when Google omits exhausted models from `models[]` while tier metadata is known
        if !hasNeon && !hasHydro && !hasClaude {
            if account.isPaidNonTrial {
                hasNeon = true
                hasHydro = true
                hasClaude = true
            } else if account.isTrialSubscription || account.normalizedTier == "FREE" {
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

        if hasNeon && hasHydro && hasClaude { return "neon+hydro+claude" }
        if hasNeon && hasHydro { return "neon+hydro" }
        if hasNeon && hasClaude { return "neon+claude" }
        if hasNeon { return "neon" }
        if hasHydro && hasClaude { return "hydro+claude" }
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
                if b.percentage == 0 {
                    let reset = QuotaFormatting.formatResetCountdown(b.resetTime, now: now)
                    if !reset.isEmpty && reset != "Ready" {
                        return "0(\(reset.replacingOccurrences(of: " ", with: "")))"
                    }
                }
                return "\(b.percentage)"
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
                ? acc.quota?.models.filter { $0.name.lowercased().contains("gemini") }.map(\.percentage).max()
                : nil
            let claudeFallback: Int? = (!blocked && claudeGroup == nil)
                ? acc.quota?.models.filter {
                    let n = $0.name.lowercased()
                    return n.contains("claude") || n.contains("opus") || n.contains("sonnet")
                }.map(\.percentage).max()
                : nil
            let gStr = formatGroupQuota(geminiGroup, fallbackPct: geminiFallback, now: now)
            let cStr = formatGroupQuota(claudeGroup, fallbackPct: claudeFallback, now: now)
            let st = shortStatus(for: acc, isActive: isActive)
            lines.append("\(idx + 1) \(acc.email) | \(tier) | \(caps) | \(gStr) | \(cStr) | \(st)")
        }
        return lines.joined(separator: "\n")
    }
}

/// Account picker & model alias normalizer for `agy-pool`.
public enum AGYPoolSelector {
    /// Resolves short aliases (`neon`, `neon-xhigh`, `hydro`, `carbon`, `opus`, `sonnet`) into real `agy --model` IDs.
    public static func normalizeModelID(_ raw: String, effort: String? = nil) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return trimmed }
        var lower = trimmed.lowercased()
        if lower.hasPrefix("ag/") {
            lower = String(lower.dropFirst(3))
        }
        let cleanEffort = effort?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()

        func withEffort(_ family: String, defaultSuffix: String, supportsXHigh: Bool) -> String {
            guard let eff = cleanEffort, !eff.isEmpty else {
                return "\(family)-\(defaultSuffix)"
            }
            switch eff {
            case "none", "minimal", "low": return "\(family)-low"
            case "medium", "med": return "\(family)-medium"
            case "high": return "\(family)-high"
            case "xhigh", "max", "ultra", "persistent": return "\(family)-\(supportsXHigh ? "xhigh" : "high")"
            default: return "\(family)-\(defaultSuffix)"
            }
        }

        switch lower {
        case "neon", "gemini-4-neon":
            return withEffort("gemini-4-neon", defaultSuffix: "high", supportsXHigh: true)
        case "neon-low": return "gemini-4-neon-low"
        case "neon-medium", "neon-med": return "gemini-4-neon-medium"
        case "neon-high": return "gemini-4-neon-high"
        case "neon-xhigh", "neon-max": return "gemini-4-neon-xhigh"

        case "hydro", "hydrogen", "gemini-4-hydrogen":
            return withEffort("gemini-4-hydrogen", defaultSuffix: "high", supportsXHigh: true)
        case "hydro-low", "hydrogen-low": return "gemini-4-hydrogen-low"
        case "hydro-medium", "hydro-med", "hydrogen-medium": return "gemini-4-hydrogen-medium"
        case "hydro-high", "hydrogen-high": return "gemini-4-hydrogen-high"
        case "hydro-xhigh", "hydro-max", "hydrogen-xhigh": return "gemini-4-hydrogen-xhigh"

        case "carbon", "gemini-4-carbon":
            return withEffort("gemini-4-carbon", defaultSuffix: "high", supportsXHigh: false)
        case "carbon-low": return "gemini-4-carbon-low"
        case "carbon-medium", "carbon-med": return "gemini-4-carbon-medium"
        case "carbon-high": return "gemini-4-carbon-high"

        case "opus", "claude-opus-5-5":
            return withEffort("claude-opus-5-5", defaultSuffix: "high", supportsXHigh: false)
        case "opus-low": return "claude-opus-5-5-low"
        case "opus-medium", "opus-med": return "claude-opus-5-5-medium"
        case "opus-high": return "claude-opus-5-5-high"

        case "sonnet", "claude-sonnet-5-5":
            return withEffort("claude-sonnet-5-5", defaultSuffix: "high", supportsXHigh: false)
        case "sonnet-low": return "claude-sonnet-5-5-low"
        case "sonnet-medium", "sonnet-med": return "claude-sonnet-5-5-medium"
        case "sonnet-high": return "claude-sonnet-5-5-high"

        case "orchestrator", "orchestrator-carbon":
            return "gemini-pro-orchestrator"
        case "orchestrator-neon":
            return "gemini-pro-orchestrator-neon"
        default:
            return trimmed
        }
    }

    /// Translates `agy-pool run <acct> ...` flags into clean arguments for real `agy`, expanding `-m` / short aliases
    /// and folding `--effort` into suffixed model IDs (since `agy` rejects `--effort` on suffixed IDs).
    public static func prepareAgyArguments(from rawArgs: [String]) -> (modelHint: String?, agyArgs: [String], quietMeta: Bool) {
        var quietMeta = false
        var explicitModel: String? = nil
        var explicitEffort: String? = nil
        var passthrough: [String] = []

        var i = 0
        var afterDoubleDash = false
        while i < rawArgs.count {
            let a = rawArgs[i]
            if afterDoubleDash {
                passthrough.append(a)
                i += 1
                continue
            }
            if a == "--" {
                afterDoubleDash = true
                i += 1
                continue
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
            // Only forward standalone --effort if the model wasn't normalized into a suffixed agy slug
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
    public static func selectAccount(
        selector: String,
        from accounts: [ManagedAccount],
        modelHint: String? = nil
    ) -> Result<ManagedAccount, AGYPoolError> {
        let sorted = ManagedAccount.sortedForDisplay(accounts)
        let q = selector.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = q.lowercased()

        if lower == "auto" || lower == "pro" || lower == "auto:pro" || lower == "trial" || lower == "auto:trial" {
            let pool: [ManagedAccount]
            if lower == "pro" || lower == "auto:pro" {
                pool = sorted.filter(\.isPaidNonTrial)
            } else if lower == "trial" || lower == "auto:trial" {
                pool = sorted.filter(\.isTrialSubscription)
            } else {
                pool = sorted
            }

            let ranked = AccountRotation.rankedHealthyAccounts(pool, modelHint: modelHint)
            guard let picked = AccountRotation.pickBestReplacement(from: ranked, modelHint: modelHint) else {
                let targetDesc = modelHint.map { "for \($0)" } ?? "with remaining quota"
                return .failure(.noEligibleAccount("no healthy \(lower) account \(targetDesc)"))
            }
            return .success(picked)
        }

        // 1-based numeric index matching `agy-pool ls`
        let chosen: ManagedAccount
        if let idx = Int(q), idx >= 1, idx <= sorted.count {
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

        // Validate health & model capability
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
        let isGemini = lower.contains("gemini") || lower.contains("neon") || lower.contains("carbon") || lower.contains("hydrogen")
        if isGemini && account.isPaidNonTrial {
            if let q = account.quota, q.quotaGroups.contains(where: { $0.displayName.lowercased().contains("gemini") }) {
                return true
            }
        }
        return false
    }
}
