import CryptoKit
import Foundation

public enum ProxyTranslators {

    // MARK: - Effort Extraction & Model Alias Resolution

    /// Extracts requested reasoning effort from Anthropic (`output_config.effort`, per-turn `messages[].output_config.effort`,
    /// `thinking`) or OpenAI (`reasoning_effort`, `reasoning.effort`) request payloads.
    /// Returns one of `"none"`, `"low"`, `"medium"`, `"high"`, `"xhigh"`, `"max"`, or `nil` if unspecified.
    public static func extractRequestedEffort(from body: [String: Any]) -> String? {
        // Explicit thinking disabled always maps to "none"
        if let thinking = body["thinking"] as? [String: Any],
           let tType = (thinking["type"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(),
           tType == "disabled" {
            return "none"
        }

        // 1. Latest per-turn Anthropic effort (Claude 5.5 per_turn_effort)
        if let messages = body["messages"] as? [[String: Any]] {
            for msg in messages.reversed() {
                if let oc = msg["output_config"] as? [String: Any],
                   let raw = oc["effort"] as? String,
                   let norm = normalizeEffortLevel(raw) {
                    return norm
                }
            }
        }

        // 2. Top-level Anthropic output_config.effort (Claude Code /model slider & /effort)
        if let oc = body["output_config"] as? [String: Any],
           let raw = oc["effort"] as? String,
           let norm = normalizeEffortLevel(raw) {
            return norm
        }

        // 3. OpenAI / Responses API reasoning effort fields
        if let raw = body["reasoning_effort"] as? String,
           let norm = normalizeEffortLevel(raw) {
            return norm
        }
        if let reasoning = body["reasoning"] as? [String: Any],
           let raw = reasoning["effort"] as? String,
           let norm = normalizeEffortLevel(raw) {
            return norm
        }

        // 4. Legacy Anthropic thinking.budget_tokens fallback
        if let thinking = body["thinking"] as? [String: Any],
           (thinking["type"] as? String)?.lowercased() == "enabled",
           let budget = (thinking["budget_tokens"] as? NSNumber)?.intValue, budget > 0 {
            if budget <= 4096 { return "low" }
            if budget <= 12000 { return "medium" }
            if budget <= 28000 { return "high" }
            return "xhigh"
        }

        return nil
    }

    public static func normalizeEffortLevel(_ raw: String) -> String? {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "none", "off", "disabled": return "none"
        case "minimal", "low": return "low"
        case "medium", "med": return "medium"
        case "high": return "high"
        case "xhigh", "extra_high", "extra-high": return "xhigh"
        case "max": return "max"
        case "ultra": return "ultra"
        case "persistent": return "persistent"
        default: return nil
        }
    }

    public static func resolveAntigravityModel(
        _ requested: String,
        effort: String? = nil,
        defaultModel: String = "claude-sonnet-5-5-high"
    ) -> String {
        let trimmed = requested.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            let fallback = defaultModel.trimmingCharacters(in: .whitespacesAndNewlines)
            return resolveAntigravityModel(fallback.isEmpty ? "claude-sonnet-5-5-high" : fallback, effort: effort, defaultModel: "claude-sonnet-5-5-high")
        }
        var stripped = trimmed
        var lower = trimmed.lowercased()
        if lower.hasPrefix("ag/") {
            stripped = String(stripped.dropFirst(3))
            lower = String(lower.dropFirst(3))
        } else if lower.hasPrefix("antigravity/") {
            stripped = String(stripped.dropFirst("antigravity/".count))
            lower = String(lower.dropFirst("antigravity/".count))
        }

        // Strip trailing [1m] style context suffix if present
        let cleanTrimmed: String
        let cleanLower: String
        if let bracket = lower.firstIndex(of: "[") {
            cleanLower = String(lower[..<bracket])
            let offset = lower.distance(from: lower.startIndex, to: bracket)
            cleanTrimmed = String(stripped.prefix(offset))
        } else {
            cleanLower = lower
            cleanTrimmed = stripped
        }

        // Already includes explicit effort suffix
        let effortSuffixes = ["-xhigh", "-high", "-medium", "-low"]
        if effortSuffixes.contains(where: { cleanLower.hasSuffix($0) }) {
            let normalizedBase: String
            if cleanLower.hasPrefix("gemini-4-helium-") {
                normalizedBase = "gemini-helium-" + cleanLower.dropFirst("gemini-4-helium-".count)
            } else if cleanLower.hasPrefix("helium-") {
                normalizedBase = "gemini-helium-" + cleanLower.dropFirst("helium-".count)
            } else {
                normalizedBase = cleanLower
            }
            return applyAntigravityEffort(to: normalizedBase, effort: effort)
        }

        let resolvedBase: String
        switch cleanLower {
        case "gemini-4-neon": resolvedBase = "gemini-4-neon-high"
        case "gemini-4-carbon": resolvedBase = "gemini-4-carbon-high"
        case "gemini-4-hydrogen": resolvedBase = "gemini-4-hydrogen-high"
        case "helium", "gemini-helium", "gemini-4-helium": resolvedBase = "gemini-helium-xhigh"
        case "orchestrator", "orchestrator-carbon": return "gemini-pro-orchestrator"
        case "orchestrator-neon": return "gemini-pro-orchestrator-neon"
        case "orchestrator-argon": return "gemini-pro-orchestrator-argon"
        case "claude-opus-5-5", "opus": resolvedBase = "claude-opus-5-5-high"
        case "claude-sonnet-5-5", "sonnet": resolvedBase = "claude-sonnet-5-5-high"
        case "haiku", "gemini-3-flash": return "gemini-3-flash"
        default:
            if cleanLower.contains("claude") && cleanLower.contains("opus") {
                resolvedBase = "claude-opus-5-5-high"
            } else if cleanLower.contains("claude") && cleanLower.contains("sonnet") {
                resolvedBase = "claude-sonnet-5-5-high"
            } else if cleanLower.contains("claude") && cleanLower.contains("haiku") {
                return "gemini-3-flash"
            } else if cleanLower.hasPrefix("gemini-4-neon") {
                resolvedBase = "gemini-4-neon-high"
            } else if cleanLower.hasPrefix("gemini-4-carbon") {
                resolvedBase = "gemini-4-carbon-high"
            } else if cleanLower.hasPrefix("gemini-4-hydrogen") {
                resolvedBase = "gemini-4-hydrogen-high"
            } else if cleanLower.hasPrefix("gemini-helium") || cleanLower.hasPrefix("gemini-4-helium") {
                resolvedBase = "gemini-helium-xhigh"
            } else {
                return cleanTrimmed
            }
        }
        return applyAntigravityEffort(to: resolvedBase, effort: effort)
    }

    /// Maps a requested effort level (`none`/`low`/`medium`/`high`/`xhigh`/`max`) onto the
    /// exact thinking-level suffixes supported by each Antigravity model family.
    private static func applyAntigravityEffort(to resolvedWithSuffix: String, effort: String?) -> String {
        guard let effort, let normalized = normalizeEffortLevel(effort) else {
            return resolvedWithSuffix
        }
        let lower = resolvedWithSuffix.lowercased()
        if lower == "gemini-3-flash" { return "gemini-3-flash" }

        var family = lower
        for suffix in ["-xhigh", "-high", "-medium", "-low"] {
            if family.hasSuffix(suffix) {
                family = String(family.dropLast(suffix.count))
                break
            }
        }

        // Antigravity live-verified thinking levels:
        // - gemini-4-neon, gemini-4-hydrogen & gemini-helium: low, medium, high, xhigh
        // - gemini-4-carbon, claude-opus-5-5, claude-sonnet-5-5: low, medium, high
        let supportsXHigh = (family == "gemini-4-neon" || family == "gemini-4-hydrogen" || family == "gemini-helium")
        let isEffortFamily = supportsXHigh
            || family == "gemini-4-carbon"
            || family == "claude-opus-5-5"
            || family == "claude-sonnet-5-5"
        guard isEffortFamily else { return resolvedWithSuffix }

        let targetSuffix: String
        switch normalized {
        case "none", "low": targetSuffix = "low"
        case "medium": targetSuffix = "medium"
        case "high": targetSuffix = "high"
        case "xhigh", "max", "ultra", "persistent": targetSuffix = supportsXHigh ? "xhigh" : "high"
        default: targetSuffix = "high"
        }
        return "\(family)-\(targetSuffix)"
    }

    // MARK: - JSON Schema Sanitizer for Gemini functionDeclarations

    private final class ExpansionBudget {
        static let maxDepth = 32
        var remaining = 8192
        var bytes = 4 * 1024 * 1024
        var exceeded = false

        func charge(_ count: Int = 1, bytes size: Int = 0) throws {
            guard remaining >= count, bytes >= size else { throw URLError(.dataLengthExceedsMaximum) }
            remaining -= count
            bytes -= size
        }
    }

    public static func sanitizeSchemaForGemini(_ raw: Any) -> Any {
        sanitizeSchemaForGemini(raw, budget: ExpansionBudget())
    }

    private static func sanitizeSchemaForGemini(_ raw: Any, budget: ExpansionBudget) -> Any {
        let fallback: [String: Any] = ["type": "object", "properties": [String: Any]()]
        guard !budget.exceeded else { return fallback }
        var defs: [String: [String: Any]] = [:]
        if let rootDict = raw as? [String: Any] {
            for key in ["$defs", "definitions"] {
                if let entries = rootDict[key] as? [String: Any] {
                    guard entries.count <= budget.remaining else { budget.exceeded = true; return fallback }
                    for (name, value) in entries where defs[name] == nil {
                        defs[name] = value as? [String: Any]
                    }
                }
            }
        }
        // Fall back as a whole; never return a partially expanded schema.
        do {
            return try sanitizeSchemaNode(raw, defs: defs, visitedRefs: [], budget: budget, depth: 0)
        } catch {
            budget.exceeded = true
            return fallback
        }
    }

    private static func isNullSchemaVariant(_ variant: [String: Any]) -> Bool {
        if let t = variant["type"] as? String, t.lowercased() == "null" { return true }
        if let types = variant["type"] as? [String],
           !types.isEmpty,
           types.allSatisfy({ $0.lowercased() == "null" }) {
            return true
        }
        if let cv = variant["const"], cv is NSNull { return true }
        return false
    }

    private static func sanitizeSchemaNode(
        _ raw: Any,
        defs: [String: [String: Any]],
        visitedRefs: Set<String>, budget: ExpansionBudget, depth: Int,
        defaultToStringIfUntyped: Bool = true
    ) throws -> Any {
        // Keep recursive frames small enough for a cooperative worker's stack,
        // including unoptimized builds. Reference chains are walked iteratively.
        guard depth < ExpansionBudget.maxDepth else { throw URLError(.dataLengthExceedsMaximum) }
        try budget.charge()
        if let arr = raw as? [Any] {
            return try arr.map { try sanitizeSchemaNode($0, defs: defs, visitedRefs: visitedRefs, budget: budget, depth: depth + 1) }
        }
        guard var dict = raw as? [String: Any] else {
            if let text = raw as? String { try budget.charge(0, bytes: text.utf8.count) }
            return raw
        }
        guard dict.count <= 8192 else { throw URLError(.dataLengthExceedsMaximum) }

        // Resolve local #/$defs/... or #/definitions/... references (with cycle guard)
        var visitedRefs = visitedRefs
        var depth = depth
        while let ref = dict["$ref"] as? String {
            try budget.charge(0, bytes: ref.utf8.count)
            let refName: String?
            if ref.hasPrefix("#/$defs/") {
                refName = String(ref.dropFirst("#/$defs/".count))
            } else if ref.hasPrefix("#/definitions/") {
                refName = String(ref.dropFirst("#/definitions/".count))
            } else {
                refName = nil
            }
            guard let refName, visitedRefs.insert(refName).inserted, var target = defs[refName] else { break }
            depth += 1
            guard depth < ExpansionBudget.maxDepth, target.count <= 8192 else { throw URLError(.dataLengthExceedsMaximum) }
            try budget.charge()
            for (k, v) in dict where k != "$ref" { target[k] = v }
            guard target.count <= 8192 else { throw URLError(.dataLengthExceedsMaximum) }
            dict = target
        }

        // Never forward unvalidated object-valued constraints: a referenced
        // dictionary here would bypass the traversal and serialization budget.
        let numericKeys: Set<String> = ["minItems", "maxItems", "minimum", "maximum"]
        if dict["items"] == nil || dict["items"] is Bool,
           let first = (dict["prefixItems"] as? [Any])?.first {
            dict["items"] = first
        }

        var out: [String: Any] = [:]
        var deferredAllOf: [[String: Any]] = []
        var deferredUnions: [[[String: Any]]] = []
        var constValue: Any? = nil
        var rawEnum: [Any]? = nil

        for k in dict.keys.sorted() {
            guard let v = dict[k] else { continue }
            if let text = v as? String { try budget.charge(0, bytes: text.utf8.count) }
            if let list = v as? [Any] {
                try budget.charge(list.count)
                for case let text as String in list { try budget.charge(0, bytes: text.utf8.count) }
            }
            if k == "const" {
                constValue = v
                continue
            }
            if k == "enum" {
                rawEnum = v as? [Any]
                continue
            }
            if k == "type" {
                if let types = v as? [String] {
                    if let nonNull = types.first(where: { $0.lowercased() != "null" }) {
                        out["type"] = nonNull
                    }
                    if types.contains(where: { $0.lowercased() == "null" }) {
                        out["nullable"] = true
                    }
                } else if let tStr = v as? String {
                    if tStr.lowercased() == "null" {
                        out["nullable"] = true
                    } else {
                        out["type"] = tStr
                    }
                }
                continue
            }
            if k == "properties" {
                guard let props = v as? [String: Any] else { continue }
                var cleanProps: [String: Any] = [:]
                for (pk, pv) in props {
                    try budget.charge(0, bytes: pk.utf8.count)
                    cleanProps[pk] = try sanitizeSchemaNode(pv as? [String: Any] ?? [:], defs: defs, visitedRefs: visitedRefs, budget: budget, depth: depth + 1)
                }
                out["properties"] = cleanProps
                continue
            }
            if k == "items" {
                let item = (v as? [Any])?.first ?? v
                out["items"] = try sanitizeSchemaNode(item as? [String: Any] ?? [:], defs: defs, visitedRefs: visitedRefs, budget: budget, depth: depth + 1)
                continue
            }
            if k == "allOf" {
                if let branches = v as? [Any] {
                    deferredAllOf.append(contentsOf: branches.compactMap { $0 as? [String: Any] })
                }
                continue
            }
            if k == "anyOf" || k == "oneOf" {
                if let variants = v as? [Any] {
                    deferredUnions.append(variants.compactMap { $0 as? [String: Any] })
                }
                continue
            }
            if k == "description", let value = v as? String { out[k] = value }
            if k == "nullable", let value = v as? Bool { out[k] = value }
            if numericKeys.contains(k), let value = v as? NSNumber { out[k] = value }
            if k == "required" || k == "propertyOrdering", let value = v as? [String] { out[k] = value }
        }

        // Merge allOf sub-schemas (Pydantic v2 / Zod intersections / $ref wrappers) cleanly
        for branch in deferredAllOf {
            guard let cleaned = try sanitizeSchemaNode(branch, defs: defs, visitedRefs: visitedRefs, budget: budget, depth: depth + 1, defaultToStringIfUntyped: false) as? [String: Any] else { continue }
            // Preserve raw `required` keys before child sanitization prunes keys defined in sibling allOf branches
            if let rawReq = branch["required"] as? [String] {
                var mergedReq = (out["required"] as? [String]) ?? []
                for r in rawReq where !mergedReq.contains(r) {
                    mergedReq.append(r)
                }
                out["required"] = mergedReq
            }
            if let bProps = cleaned["properties"] as? [String: Any] {
                var mergedProps = (out["properties"] as? [String: Any]) ?? [:]
                for (pk, pv) in bProps where mergedProps[pk] == nil {
                    mergedProps[pk] = pv
                }
                out["properties"] = mergedProps
            }
            if let bReq = cleaned["required"] as? [String] {
                var mergedReq = (out["required"] as? [String]) ?? []
                for r in bReq where !mergedReq.contains(r) {
                    mergedReq.append(r)
                }
                out["required"] = mergedReq
            }
            if (cleaned["nullable"] as? Bool) == true {
                out["nullable"] = true
            }
            for ck in cleaned.keys.sorted() where ck != "properties" && ck != "required" && ck != "nullable" && out[ck] == nil {
                out[ck] = cleaned[ck]
            }
        }

        applySchemaLiterals(rawEnum, constValue, to: &out)
        try applySchemaUnions(deferredUnions, to: &out, defs: defs, visitedRefs: visitedRefs, budget: budget, depth: depth)
        return finalizedSchema(out, defaultToStringIfUntyped: defaultToStringIfUntyped)
    }

    private static func applySchemaLiterals(_ rawEnum: [Any]?, _ constValue: Any?, to out: inout [String: Any]) {
        // Gemini Schema.enum only allows non-empty string arrays paired with type: "string".
        if let rawEnum {
            let stringValues = rawEnum.compactMap { $0 as? String }
            if !stringValues.isEmpty {
                out["enum"] = stringValues
                if rawEnum.contains(where: { $0 is NSNull }) { out["nullable"] = true }
                out["type"] = "string"
            } else if out["type"] == nil {
                if rawEnum.contains(where: { ($0 as? NSNumber).map { CFGetTypeID($0) == CFBooleanGetTypeID() } == true }) {
                    out["type"] = "boolean"
                } else if rawEnum.contains(where: { $0 is NSNumber }) {
                    out["type"] = "number"
                }
            }
        }

        if let cv = constValue {
            if let s = cv as? String {
                if out["enum"] == nil { out["enum"] = [s] }
                out["type"] = "string"
            } else if cv is NSNull {
                out["nullable"] = true
            } else if let num = cv as? NSNumber {
                if out["type"] == nil {
                    out["type"] = (CFGetTypeID(num) == CFBooleanGetTypeID()) ? "boolean" : "number"
                }
            }
        }
    }

    private static func applySchemaUnions(_ deferredUnions: [[[String: Any]]], to out: inout [String: Any],
        defs: [String: [String: Any]], visitedRefs: Set<String>, budget: ExpansionBudget, depth: Int
    ) throws {
        // Process anyOf / oneOf deterministically after direct keys so direct constraints always win
        for variants in deferredUnions {
            let nonNullVariants = variants.filter { !isNullSchemaVariant($0) }
            if nonNullVariants.count < variants.count {
                out["nullable"] = true
            }
            // Preserve all string literals across TypeBox/Zod literal unions (`anyOf: [{const:"a"}, {const:"b"}]`)
            if nonNullVariants.count > 1 {
                var mergedEnum: [String] = []
                var seen = Set<String>()
                var allStringLiterals = true
                for variant in nonNullVariants {
                    if let s = variant["const"] as? String {
                        try budget.charge(0, bytes: s.utf8.count)
                        if seen.insert(s).inserted { mergedEnum.append(s) }
                    } else if let e = variant["enum"] as? [String], !e.isEmpty {
                        try budget.charge(e.count)
                        for item in e {
                            try budget.charge(0, bytes: item.utf8.count)
                            if seen.insert(item).inserted { mergedEnum.append(item) }
                        }
                    } else {
                        allStringLiterals = false
                        break
                    }
                }
                if allStringLiterals && !mergedEnum.isEmpty {
                    out["type"] = "string"
                    if out["enum"] == nil { out["enum"] = mergedEnum }
                    continue
                }
            }
            if let firstNonNull = nonNullVariants.first,
               let cleaned = try sanitizeSchemaNode(firstNonNull, defs: defs, visitedRefs: visitedRefs, budget: budget, depth: depth + 1, defaultToStringIfUntyped: false) as? [String: Any] {
                for ck in cleaned.keys.sorted() where out[ck] == nil {
                    out[ck] = cleaned[ck]
                }
            }
        }
    }

    private static func finalizedSchema(_ schema: [String: Any], defaultToStringIfUntyped: Bool) -> [String: Any] {
        var out = schema
        // Drop dangling `required` keys that aren't defined in `properties` (Gemini rejects with HTTP 400)
        if let req = out["required"] as? [String] {
            if let props = out["properties"] as? [String: Any] {
                let valid = req.filter { props[$0] != nil }
                if valid.isEmpty {
                    out.removeValue(forKey: "required")
                } else {
                    out["required"] = valid
                }
            } else {
                out.removeValue(forKey: "required")
            }
        }

        if out["type"] == nil {
            if out["properties"] != nil {
                out["type"] = "object"
            } else if out["items"] != nil {
                out["type"] = "array"
            } else if defaultToStringIfUntyped {
                out["type"] = "string"
            }
        }
        let type = (out["type"] as? String)?.lowercased()
        if type != "object" {
            out["properties"] = nil
            out["required"] = nil
            out["propertyOrdering"] = nil
        }
        if type != "array" {
            out["items"] = nil
            out["minItems"] = nil
            out["maxItems"] = nil
        } else if out["items"] == nil {
            out["items"] = ["type": "string"]
        }
        return out
    }

    private static func sanitizeToolParametersForGemini(_ raw: Any, budget: ExpansionBudget) -> Any {
        let sanitized = sanitizeSchemaForGemini(raw, budget: budget)
        if var d = sanitized as? [String: Any] {
            if (d["type"] as? String) != "object" && d["properties"] == nil {
                d = ["type": "object", "properties": [String: Any]()]
            } else if d["properties"] != nil {
                d["type"] = "object"
            }
            if let req = d["required"] as? [String] {
                if let props = d["properties"] as? [String: Any] {
                    let valid = req.filter { props[$0] != nil }
                    if valid.isEmpty { d.removeValue(forKey: "required") } else { d["required"] = valid }
                } else {
                    d.removeValue(forKey: "required")
                }
            }
            return d
        }
        return ["type": "object", "properties": [String: Any]()]
    }

    // Public, nonthrowing translators retain their whole-schema fallback. The
    // proxy must not silently send a tool with its constraints removed.
    static func checkedAntigravityRequest(body: [String: Any], isAnthropic: Bool, resolvedModel: String,
                                          projectId: String?, namespace: String) throws -> [String: Any] {
        let budget = ExpansionBudget()
        let request = isAnthropic
            ? anthropicToAntigravity(body: body, resolvedModel: resolvedModel, projectId: projectId, namespace: namespace, budget: budget)
            : openAIToAntigravity(body: body, resolvedModel: resolvedModel, projectId: projectId, namespace: namespace, budget: budget)
        guard !budget.exceeded else { throw URLError(.dataLengthExceedsMaximum) }
        return request
    }

    // MARK: - Anthropic Messages -> Antigravity v1internal

    public static func anthropicToAntigravity(
        body: [String: Any],
        resolvedModel: String,
        projectId: String?, namespace: String = ""
    ) -> [String: Any] {
        anthropicToAntigravity(body: body, resolvedModel: resolvedModel, projectId: projectId, namespace: namespace, budget: ExpansionBudget())
    }

    private static func anthropicToAntigravity(body: [String: Any], resolvedModel: String, projectId: String?,
                                                namespace: String, budget: ExpansionBudget) -> [String: Any] {
        var inner: [String: Any] = [:]

        // 1. System prompt (additional in-band system/developer messages from `messages` are appended below)
        var systemParts: [[String: Any]] = []
        if let sysStr = body["system"] as? String, !sysStr.isEmpty {
            systemParts.append(["text": sysStr])
        } else if let sysBlocks = body["system"] as? [[String: Any]] {
            for block in sysBlocks {
                if let text = block["text"] as? String, !text.isEmpty {
                    systemParts.append(["text": text])
                }
            }
        }

        // 2. Build tool_use id -> name lookup for tool_result association
        var toolIdToName: [String: String] = [:]
        let rawMessages = (body["messages"] as? [[String: Any]]) ?? []
        for msg in rawMessages {
            if let blocks = msg["content"] as? [[String: Any]] {
                for b in blocks {
                    if (b["type"] as? String) == "tool_use",
                       let id = b["id"] as? String,
                       let name = b["name"] as? String {
                        toolIdToName[id] = name
                    }
                }
            }
        }

        // 3. Convert messages to Gemini contents:
        //    - Leading system/developer messages (before any conversation turn) go into `systemInstruction`.
        //    - Mid-conversation system/developer messages stay in-place as `role: "user"` so they NEVER
        //      mutate `systemInstruction` at position 0 and invalidate Gemini's implicit prefix cache.
        let isGeminiModel = resolvedModel.lowercased().contains("gemini")
        var contents: [[String: Any]] = []
        for msg in rawMessages {
            let roleRaw = ((msg["role"] as? String) ?? "user").lowercased()
            if roleRaw == "system" || roleRaw == "developer" {
                var extracted: [String] = []
                if let text = msg["content"] as? String, !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    extracted.append(text)
                } else if let blocks = msg["content"] as? [[String: Any]] {
                    for b in blocks {
                        if let t = b["text"] as? String, !t.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                            extracted.append(t)
                        }
                    }
                }
                if !extracted.isEmpty {
                    if contents.isEmpty {
                        for t in extracted { systemParts.append(["text": t]) }
                    } else {
                        let inlineParts: [[String: Any]] = extracted.map { ["text": $0] }
                        appendContent(&contents, role: "user", parts: inlineParts)
                    }
                }
                continue
            }
            let role = (roleRaw == "assistant") ? "model" : "user"
            var parts: [[String: Any]] = []

            if let text = msg["content"] as? String {
                if !text.isEmpty { parts.append(["text": text]) }
            } else if let blocks = msg["content"] as? [[String: Any]] {
                var trailingImages: [[String: Any]] = []
                for b in blocks {
                    let bType = (b["type"] as? String) ?? ""
                    switch bType {
                    case "text":
                        if let t = b["text"] as? String, !t.isEmpty {
                            parts.append(["text": t])
                        }
                    case "image":
                        if let src = b["source"] as? [String: Any],
                           (src["type"] as? String) == "base64",
                           let mediaType = src["media_type"] as? String,
                           let data = src["data"] as? String {
                            parts.append(["inlineData": ["mimeType": mediaType, "data": data]])
                        }
                    case "tool_use":
                        let name = (b["name"] as? String) ?? "tool"
                        let id = (b["id"] as? String) ?? "call_idx_\(contents.count)_\(parts.count)"
                        let input = (b["input"] as? [String: Any]) ?? [:]
                        var fcPart: [String: Any] = ["functionCall": ["id": id, "name": name, "args": input]]
                        if isGeminiModel {
                            fcPart["thoughtSignature"] = lookupThoughtSignature(for: id, namespace: namespace) ?? geminiSkipThoughtSignatureSentinel
                        }
                        parts.append(fcPart)
                    case "tool_result":
                        let toolUseId = (b["tool_use_id"] as? String) ?? ""
                        let name = toolIdToName[toolUseId] ?? "tool"
                        let extracted = extractAnthropicToolResultContent(b["content"])
                        let isErr = (b["is_error"] as? Bool) == true
                        let respObj: [String: Any] = isErr
                            ? ["error": extracted.text]
                            : ["result": extracted.text]
                        parts.append([
                            "functionResponse": [
                                "id": toolUseId,
                                "name": name,
                                "response": respObj
                            ]
                        ])
                        trailingImages.append(contentsOf: extracted.images)
                    default:
                        break
                    }
                }
                if !trailingImages.isEmpty {
                    parts.append(contentsOf: trailingImages)
                }
            }

            if !parts.isEmpty {
                appendContent(&contents, role: role, parts: parts)
            }
        }
        if !systemParts.isEmpty {
            inner["systemInstruction"] = ["parts": systemParts]
        }
        if contents.isEmpty {
            contents.append(["role": "user", "parts": [["text": " "]]])
        }
        inner["contents"] = contents

        // 4. Tools
        if let tools = body["tools"] as? [[String: Any]], !tools.isEmpty {
            var decls: [[String: Any]] = []
            for t in tools {
                guard let name = t["name"] as? String, !name.isEmpty else { continue }
                var decl: [String: Any] = ["name": name]
                if let desc = t["description"] as? String, !desc.isEmpty {
                    decl["description"] = desc
                }
                if let schema = t["input_schema"] {
                    decl["parameters"] = sanitizeToolParametersForGemini(schema, budget: budget)
                }
                decls.append(decl)
            }
            if !decls.isEmpty {
                inner["tools"] = [["functionDeclarations": decls]]
                if let tc = mapAnthropicToolChoiceForGemini(body["tool_choice"]) {
                    inner["toolConfig"] = ["functionCallingConfig": tc]
                }
            }
        }

        // 5. Generation config
        var genCfg: [String: Any] = [:]
        if let maxTokens = (body["max_tokens"] as? NSNumber)?.intValue, maxTokens > 0 {
            genCfg["maxOutputTokens"] = maxTokens
        }
        if let temp = (body["temperature"] as? NSNumber)?.doubleValue {
            genCfg["temperature"] = temp
        }
        if let topP = (body["top_p"] as? NSNumber)?.doubleValue {
            genCfg["topP"] = topP
        }
        if let stops = body["stop_sequences"] as? [String], !stops.isEmpty {
            genCfg["stopSequences"] = stops
        }
        if !genCfg.isEmpty {
            inner["generationConfig"] = genCfg
        }

        return wrapV1Internal(inner: inner, model: resolvedModel, projectId: projectId)
    }

    // MARK: - OpenAI Chat Completions -> Antigravity v1internal

    public static func openAIToAntigravity(
        body: [String: Any],
        resolvedModel: String,
        projectId: String?, namespace: String = ""
    ) -> [String: Any] {
        openAIToAntigravity(body: body, resolvedModel: resolvedModel, projectId: projectId, namespace: namespace, budget: ExpansionBudget())
    }

    private static func openAIToAntigravity(body: [String: Any], resolvedModel: String, projectId: String?,
                                             namespace: String, budget: ExpansionBudget) -> [String: Any] {
        var inner: [String: Any] = [:]
        var systemParts: [[String: Any]] = []
        var toolIdToName: [String: String] = [:]

        let rawMessages = (body["messages"] as? [[String: Any]]) ?? []
        for msg in rawMessages {
            if let tcs = msg["tool_calls"] as? [[String: Any]] {
                for tc in tcs {
                    if let id = tc["id"] as? String,
                       let fn = tc["function"] as? [String: Any],
                       let name = fn["name"] as? String {
                        toolIdToName[id] = name
                    }
                }
            }
        }

        let isGeminiModel = resolvedModel.lowercased().contains("gemini")
        var contents: [[String: Any]] = []
        for msg in rawMessages {
            let roleRaw = ((msg["role"] as? String) ?? "user").lowercased()
            if roleRaw == "system" || roleRaw == "developer" {
                let text = extractOpenAIContentText(msg["content"])
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if contents.isEmpty {
                        systemParts.append(["text": text])
                    } else {
                        appendContent(&contents, role: "user", parts: [["text": text]])
                    }
                }
                continue
            }

            if roleRaw == "tool" {
                let callId = (msg["tool_call_id"] as? String) ?? ""
                let supplied = (msg["name"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                let name = supplied.isEmpty ? (toolIdToName[callId] ?? "tool") : supplied
                let extracted = extractOpenAIContentAndImages(msg["content"])
                var toolParts: [[String: Any]] = [[
                    "functionResponse": [
                        "id": callId,
                        "name": name,
                        "response": ["result": extracted.text]
                    ]
                ]]
                toolParts.append(contentsOf: extracted.images)
                appendContent(&contents, role: "user", parts: toolParts)
                continue
            }

            let role = (roleRaw == "assistant") ? "model" : "user"
            var parts: [[String: Any]] = []

            if let text = msg["content"] as? String, !text.isEmpty {
                parts.append(["text": text])
            } else if let blocks = msg["content"] as? [[String: Any]] {
                for b in blocks {
                    let bType = (b["type"] as? String) ?? ""
                    if bType == "text", let t = b["text"] as? String, !t.isEmpty {
                        parts.append(["text": t])
                    } else if bType == "image_url",
                              let imgObj = b["image_url"] as? [String: Any],
                              let urlStr = imgObj["url"] as? String,
                              let parsed = parseDataURI(urlStr) {
                        parts.append(["inlineData": ["mimeType": parsed.mimeType, "data": parsed.base64]])
                    }
                }
            }

            if let tcs = msg["tool_calls"] as? [[String: Any]] {
                for tc in tcs {
                    let id = (tc["id"] as? String) ?? "call_idx_\(contents.count)_\(parts.count)"
                    let fn = (tc["function"] as? [String: Any]) ?? [:]
                    let name = (fn["name"] as? String) ?? "tool"
                    let argsStr = (fn["arguments"] as? String) ?? "{}"
                    let argsObj = (try? JSONSerialization.jsonObject(with: Data(argsStr.utf8)) as? [String: Any]) ?? [:]
                    var fcPart: [String: Any] = ["functionCall": ["id": id, "name": name, "args": argsObj]]
                    if isGeminiModel {
                        fcPart["thoughtSignature"] = lookupThoughtSignature(for: id, namespace: namespace) ?? geminiSkipThoughtSignatureSentinel
                    }
                    parts.append(fcPart)
                }
            }

            if !parts.isEmpty {
                appendContent(&contents, role: role, parts: parts)
            }
        }

        if !systemParts.isEmpty {
            inner["systemInstruction"] = ["parts": systemParts]
        }
        if contents.isEmpty {
            contents.append(["role": "user", "parts": [["text": " "]]])
        }
        inner["contents"] = contents

        if let tools = body["tools"] as? [[String: Any]], !tools.isEmpty {
            var decls: [[String: Any]] = []
            for t in tools {
                guard let fn = t["function"] as? [String: Any],
                      let name = fn["name"] as? String, !name.isEmpty else { continue }
                var decl: [String: Any] = ["name": name]
                if let desc = fn["description"] as? String, !desc.isEmpty {
                    decl["description"] = desc
                }
                if let params = fn["parameters"] {
                    decl["parameters"] = sanitizeToolParametersForGemini(params, budget: budget)
                }
                decls.append(decl)
            }
            if !decls.isEmpty {
                inner["tools"] = [["functionDeclarations": decls]]
                if let tc = mapOpenAIToolChoiceForGemini(body["tool_choice"]) {
                    inner["toolConfig"] = ["functionCallingConfig": tc]
                }
            }
        }

        var genCfg: [String: Any] = [:]
        if let maxTokens = (body["max_completion_tokens"] as? NSNumber)?.intValue ?? (body["max_tokens"] as? NSNumber)?.intValue, maxTokens > 0 {
            genCfg["maxOutputTokens"] = maxTokens
        }
        if let temp = (body["temperature"] as? NSNumber)?.doubleValue {
            genCfg["temperature"] = temp
        }
        if let topP = (body["top_p"] as? NSNumber)?.doubleValue {
            genCfg["topP"] = topP
        }
        if let stopStr = body["stop"] as? String, !stopStr.isEmpty {
            genCfg["stopSequences"] = [stopStr]
        } else if let stops = body["stop"] as? [String], !stops.isEmpty {
            genCfg["stopSequences"] = stops
        }
        if !genCfg.isEmpty {
            inner["generationConfig"] = genCfg
        }

        return wrapV1Internal(inner: inner, model: resolvedModel, projectId: projectId)
    }

    // MARK: - Antigravity Response -> Anthropic Messages JSON

    public static func antigravityToAnthropicResponse(_ data: Data, requestedModel: String, namespace: String = "") -> Data {
        var lastThoughtSignature: String?
        let parsed = extractAntigravityParts(data, lastThoughtSignature: &lastThoughtSignature)
        if let message = parsed.errorMessage { return errorResponse(message, anthropic: true) }
        var contentBlocks: [[String: Any]] = []
        var hasToolUse = false

        for part in parsed.parts {
            if part.isThought {
                if let text = part.text, !text.isEmpty {
                    contentBlocks.append(["type": "thinking", "thinking": text])
                }
            } else if let text = part.text, !text.isEmpty {
                contentBlocks.append(["type": "text", "text": text])
            } else if let fnName = part.functionName {
                hasToolUse = true
                let toolId = part.functionId ?? "toolu_\(UUID().uuidString.prefix(12))"
                if let sig = part.thoughtSignature {
                    storeThoughtSignature(sig, for: toolId, namespace: namespace)
                }
                contentBlocks.append([
                    "type": "tool_use",
                    "id": toolId,
                    "name": fnName,
                    "input": part.functionArgs ?? [:]
                ])
            }
        }
        if contentBlocks.isEmpty {
            contentBlocks.append(["type": "text", "text": ""])
        }

        let stopReason = mapAnthropicStopReason(parsed.finishReason, hasToolUse: hasToolUse)
        var usageDict: [String: Any] = [
            "input_tokens": max(0, parsed.inputTokens - parsed.cacheReadTokens),
            "output_tokens": parsed.outputTokens
        ]
        if parsed.cacheReadTokens > 0 {
            usageDict["cache_read_input_tokens"] = parsed.cacheReadTokens
        }
        let response: [String: Any] = [
            "id": parsed.responseId ?? "msg_\(UUID().uuidString.prefix(16))",
            "type": "message",
            "role": "assistant",
            "model": requestedModel,
            "content": contentBlocks,
            "stop_reason": stopReason,
            "stop_sequence": NSNull(),
            "usage": usageDict
        ]
        return (try? JSONSerialization.data(withJSONObject: response)) ?? Data("{}".utf8)
    }

    // MARK: - Antigravity Response -> OpenAI Chat Completion JSON

    public static func antigravityToOpenAIResponse(_ data: Data, requestedModel: String, namespace: String = "") -> Data {
        var lastThoughtSignature: String?
        let parsed = extractAntigravityParts(data, lastThoughtSignature: &lastThoughtSignature)
        if let message = parsed.errorMessage { return errorResponse(message, anthropic: false) }
        var textChunks: [String] = []
        var thoughtChunks: [String] = []
        var toolCalls: [[String: Any]] = []

        for part in parsed.parts {
            if part.isThought {
                if let t = part.text, !t.isEmpty {
                    thoughtChunks.append(t)
                }
            } else if let t = part.text {
                textChunks.append(t)
            } else if let fnName = part.functionName {
                let argsData = (try? JSONSerialization.data(withJSONObject: part.functionArgs ?? [:], options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
                let argsStr = String(data: argsData, encoding: .utf8) ?? "{}"
                let toolId = part.functionId ?? "call_\(UUID().uuidString.prefix(12))"
                if let sig = part.thoughtSignature {
                    storeThoughtSignature(sig, for: toolId, namespace: namespace)
                }
                toolCalls.append([
                    "id": toolId,
                    "type": "function",
                    "function": [
                        "name": fnName,
                        "arguments": argsStr
                    ]
                ])
            }
        }

        var message: [String: Any] = ["role": "assistant"]
        let joinedText = textChunks.joined()
        message["content"] = joinedText.isEmpty && !toolCalls.isEmpty ? NSNull() : joinedText
        if !thoughtChunks.isEmpty {
            message["reasoning_content"] = thoughtChunks.joined()
        }
        if !toolCalls.isEmpty {
            message["tool_calls"] = toolCalls
        }

        let finishReason = mapOpenAIFinishReason(parsed.finishReason, hasToolUse: !toolCalls.isEmpty)
        var usageObj: [String: Any] = [
            "prompt_tokens": parsed.inputTokens,
            "completion_tokens": parsed.outputTokens,
            "total_tokens": parsed.inputTokens + parsed.outputTokens
        ]
        if parsed.cacheReadTokens > 0 {
            usageObj["prompt_tokens_details"] = ["cached_tokens": parsed.cacheReadTokens]
        }
        if parsed.reasoningTokens > 0 {
            usageObj["completion_tokens_details"] = ["reasoning_tokens": parsed.reasoningTokens]
        }
        let response: [String: Any] = [
            "id": parsed.responseId ?? "chatcmpl-\(UUID().uuidString.prefix(16))",
            "object": "chat.completion",
            "created": Int(Date().timeIntervalSince1970),
            "model": requestedModel,
            "choices": [[
                "index": 0,
                "message": message,
                "finish_reason": finishReason
            ]],
            "usage": usageObj
        ]
        return (try? JSONSerialization.data(withJSONObject: response)) ?? Data("{}".utf8)
    }

    // MARK: - /v1/models Response

    public static func buildModelsListResponse(
        accounts: [ManagedAccount],
        config: ProxyConfig,
        codexModels: [CatalogModel] = []
    ) -> Data {
        let catalog = config.catalogModels(accounts: accounts, codexModels: codexModels)
        let now = Int(Date().timeIntervalSince1970)
        let items: [[String: Any]] = catalog.map { item in
            [
                "id": item.id,
                "object": "model",
                "type": "model",
                "display_name": "\(item.name) · \(item.providerLabel)",
                "created": now,
                "owned_by": item.providerLabel
            ]
        }
        let body: [String: Any] = ["object": "list", "data": items]
        return (try? JSONSerialization.data(withJSONObject: body, options: [.withoutEscapingSlashes])) ?? Data("{\"object\":\"list\",\"data\":[]}".utf8)
    }

    /// Strips unsigned thinking blocks from Anthropic message history so switching mid-chat from
    /// Gemini/Codex/DeepSeek to a real Anthropic upstream (e.g. SKD API) never fails signature validation.
    /// Preserves intentionally empty `role: "system"` metadata messages (e.g. Claude Code's
    /// `{"role": "system", "content": [], "output_config": {"effort": "high"}}`) verbatim without
    /// injecting whitespace text blocks that Anthropic rejects with HTTP 400.
    public static func sanitizeAnthropicHistoryForPassthrough(_ body: [String: Any]) -> [String: Any] {
        guard let rawMessages = body["messages"] as? [[String: Any]] else { return body }
        var cleanedMessages: [[String: Any]] = []
        cleanedMessages.reserveCapacity(rawMessages.count)

        for var msg in rawMessages {
            let role = ((msg["role"] as? String) ?? "").lowercased()
            if let blocks = msg["content"] as? [[String: Any]] {
                // Leave intentionally empty content arrays (such as system `output_config` markers) untouched.
                if blocks.isEmpty {
                    cleanedMessages.append(msg)
                    continue
                }
                let kept = blocks.filter { b in
                    let t = (b["type"] as? String) ?? ""
                    if t == "thinking" {
                        let sig = (b["signature"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        return !sig.isEmpty
                    }
                    if t == "redacted_thinking" {
                        let data = (b["data"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        return !data.isEmpty
                    }
                    if t == "text", (b["text"] as? String)?.isEmpty != false { return false }
                    // Anthropic rejects whitespace-only text blocks inside in-band `role: "system"` messages.
                    if role == "system" && t == "text" {
                        let txt = (b["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                        return !txt.isEmpty
                    }
                    return true
                }
                if kept.isEmpty {
                    if role == "system" {
                        // Keep metadata-carrying system messages (e.g. `output_config`) with empty `content: []`;
                        // drop bare system messages that have no metadata left.
                        let hasExtraMetadata = msg.keys.contains { $0 != "role" && $0 != "content" }
                        if hasExtraMetadata {
                            msg["content"] = [[String: Any]]()
                            cleanedMessages.append(msg)
                        }
                        continue
                    }
                    msg["content"] = [["type": "text", "text": "..."]]
                } else {
                    msg["content"] = kept
                }
            }
            cleanedMessages.append(msg)
        }
        var out = body
        out["messages"] = cleanedMessages
        return out
    }

    // MARK: - Streaming SSE Converters

    public final class AnthropicSSEConverter {
        private let requestedModel: String
        private let messageId: String
        private var started = false
        private var blockIndex = 0
        private var openBlockType: String? = nil // "thinking" or "text"
        private var hasToolUse = false
        private var inputTokens = 0
        private var outputTokens = 0
        private var cacheReadTokens = 0
        private var lastFinishReason: String? = nil
        public private(set) var failedErrorMessage: String? = nil
        public private(set) var failedErrorCode: Int? = nil
        public var sawTerminal: Bool { lastFinishReason != nil }
        private let namespace: String

        public init(requestedModel: String, messageId: String = "msg_\(UUID().uuidString.prefix(16))", namespace: String = "") {
            self.namespace = namespace
            self.requestedModel = requestedModel
            self.messageId = messageId
        }

        private var lastThoughtSignature: String?

        public func processAntigravityChunk(_ data: Data) -> [String] {
            if failedErrorMessage != nil { return [] }
            let parsed = extractAntigravityParts(data, lastThoughtSignature: &lastThoughtSignature)
            if let errMsg = parsed.errorMessage {
                failedErrorMessage = errMsg
                failedErrorCode = parsed.errorCode
                var events: [String] = []
                closeCurrentBlock(&events)
                events.append(formatSSE(event: "error", json: [
                    "type": "error",
                    "error": ["type": "api_error", "message": errMsg]
                ]))
                return events
            }
            if parsed.inputTokens > 0 { inputTokens = max(inputTokens, parsed.inputTokens) }
            if parsed.outputTokens > 0 { outputTokens = max(outputTokens, parsed.outputTokens) }
            if parsed.cacheReadTokens > 0 { cacheReadTokens = max(cacheReadTokens, parsed.cacheReadTokens) }
            if let fr = parsed.finishReason { lastFinishReason = fr }
            guard !parsed.parts.isEmpty || sawTerminal || parsed.inputTokens > 0 else { return [] }

            var events: [String] = []
            if !started {
                started = true
                var startUsage: [String: Any] = [
                    "input_tokens": max(0, inputTokens - cacheReadTokens),
                    "output_tokens": 0
                ]
                if cacheReadTokens > 0 {
                    startUsage["cache_read_input_tokens"] = cacheReadTokens
                }
                let startPayload: [String: Any] = [
                    "type": "message_start",
                    "message": [
                        "id": parsed.responseId ?? messageId,
                        "type": "message",
                        "role": "assistant",
                        "model": requestedModel,
                        "content": [],
                        "stop_reason": NSNull(),
                        "stop_sequence": NSNull(),
                        "usage": startUsage
                    ]
                ]
                events.append(formatSSE(event: "message_start", json: startPayload))
            }

            for part in parsed.parts {
                if part.isThought, let t = part.text, !t.isEmpty {
                    if openBlockType != "thinking" {
                        closeCurrentBlock(&events)
                        openBlockType = "thinking"
                        events.append(formatSSE(event: "content_block_start", json: [
                            "type": "content_block_start",
                            "index": blockIndex,
                            "content_block": ["type": "thinking", "thinking": ""]
                        ]))
                    }
                    events.append(formatSSE(event: "content_block_delta", json: [
                        "type": "content_block_delta",
                        "index": blockIndex,
                        "delta": ["type": "thinking_delta", "thinking": t]
                    ]))
                } else if let t = part.text, !t.isEmpty {
                    if openBlockType != "text" {
                        closeCurrentBlock(&events)
                        openBlockType = "text"
                        events.append(formatSSE(event: "content_block_start", json: [
                            "type": "content_block_start",
                            "index": blockIndex,
                            "content_block": ["type": "text", "text": ""]
                        ]))
                    }
                    events.append(formatSSE(event: "content_block_delta", json: [
                        "type": "content_block_delta",
                        "index": blockIndex,
                        "delta": ["type": "text_delta", "text": t]
                    ]))
                } else if let fnName = part.functionName {
                    closeCurrentBlock(&events)
                    hasToolUse = true
                    let toolId = part.functionId ?? "toolu_\(UUID().uuidString.prefix(12))"
                    if let sig = part.thoughtSignature {
                        ProxyTranslators.storeThoughtSignature(sig, for: toolId, namespace: namespace)
                    }
                    events.append(formatSSE(event: "content_block_start", json: [
                        "type": "content_block_start",
                        "index": blockIndex,
                        "content_block": [
                            "type": "tool_use",
                            "id": toolId,
                            "name": fnName,
                            "input": [String: Any]()
                        ]
                    ]))
                    let argsData = (try? JSONSerialization.data(withJSONObject: part.functionArgs ?? [:], options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
                    let argsStr = String(data: argsData, encoding: .utf8) ?? "{}"
                    events.append(formatSSE(event: "content_block_delta", json: [
                        "type": "content_block_delta",
                        "index": blockIndex,
                        "delta": ["type": "input_json_delta", "partial_json": argsStr]
                    ]))
                    events.append(formatSSE(event: "content_block_stop", json: [
                        "type": "content_block_stop",
                        "index": blockIndex
                    ]))
                    blockIndex += 1
                }
            }
            return events
        }

        public func finish() -> [String] {
            if failedErrorMessage != nil { return [] }
            var events: [String] = []
            if !started {
                started = true
                var startUsage: [String: Any] = [
                    "input_tokens": max(0, inputTokens - cacheReadTokens),
                    "output_tokens": 0
                ]
                if cacheReadTokens > 0 {
                    startUsage["cache_read_input_tokens"] = cacheReadTokens
                }
                events.append(formatSSE(event: "message_start", json: [
                    "type": "message_start",
                    "message": [
                        "id": messageId,
                        "type": "message",
                        "role": "assistant",
                        "model": requestedModel,
                        "content": [],
                        "stop_reason": NSNull(),
                        "stop_sequence": NSNull(),
                        "usage": startUsage
                    ]
                ]))
            }
            closeCurrentBlock(&events)
            let stopReason = ProxyTranslators.mapAnthropicStopReason(lastFinishReason, hasToolUse: hasToolUse)
            var deltaUsage: [String: Any] = ["output_tokens": outputTokens]
            if inputTokens > 0 {
                deltaUsage["input_tokens"] = max(0, inputTokens - cacheReadTokens)
            }
            if cacheReadTokens > 0 {
                deltaUsage["cache_read_input_tokens"] = cacheReadTokens
            }
            events.append(formatSSE(event: "message_delta", json: [
                "type": "message_delta",
                "delta": ["stop_reason": stopReason, "stop_sequence": NSNull()],
                "usage": deltaUsage
            ]))
            events.append(formatSSE(event: "message_stop", json: ["type": "message_stop"]))
            return events
        }

        private func closeCurrentBlock(_ events: inout [String]) {
            if openBlockType != nil {
                events.append(formatSSE(event: "content_block_stop", json: [
                    "type": "content_block_stop",
                    "index": blockIndex
                ]))
                blockIndex += 1
                openBlockType = nil
            }
        }

        private func formatSSE(event: String, json: [String: Any]) -> String {
            let data = (try? JSONSerialization.data(withJSONObject: json)) ?? Data("{}".utf8)
            let str = String(data: data, encoding: .utf8) ?? "{}"
            return "event: \(event)\ndata: \(str)\n\n"
        }
    }

    public final class OpenAISSEConverter {
        private let requestedModel: String
        private let completionId: String
        private let created: Int
        private var sentRole = false
        private var toolIndex = 0
        private var hasToolUse = false
        private var lastFinishReason: String? = nil
        private var inputTokens = 0
        private var outputTokens = 0
        private var cacheReadTokens = 0
        private var reasoningTokens = 0
        public private(set) var failedErrorMessage: String? = nil
        public private(set) var failedErrorCode: Int? = nil
        public var sawTerminal: Bool { lastFinishReason != nil }
        private let namespace: String

        public init(requestedModel: String, completionId: String = "chatcmpl-\(UUID().uuidString.prefix(16))", namespace: String = "") {
            self.namespace = namespace
            self.requestedModel = requestedModel
            self.completionId = completionId
            self.created = Int(Date().timeIntervalSince1970)
        }

        private var lastThoughtSignature: String?

        public func processAntigravityChunk(_ data: Data) -> [String] {
            if failedErrorMessage != nil { return [] }
            let parsed = extractAntigravityParts(data, lastThoughtSignature: &lastThoughtSignature)
            if let errMsg = parsed.errorMessage {
                failedErrorMessage = errMsg
                failedErrorCode = parsed.errorCode
                let payload: [String: Any] = ["error": ["message": errMsg, "type": "proxy_error"]]
                let d = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
                return ["data: \(String(data: d, encoding: .utf8) ?? "{}")\n\n", "data: [DONE]\n\n"]
            }
            if parsed.inputTokens > 0 { inputTokens = max(inputTokens, parsed.inputTokens) }
            if parsed.outputTokens > 0 { outputTokens = max(outputTokens, parsed.outputTokens) }
            if parsed.cacheReadTokens > 0 { cacheReadTokens = max(cacheReadTokens, parsed.cacheReadTokens) }
            if parsed.reasoningTokens > 0 { reasoningTokens = max(reasoningTokens, parsed.reasoningTokens) }
            if let fr = parsed.finishReason { lastFinishReason = fr }

            var events: [String] = []
            for part in parsed.parts {
                var delta: [String: Any] = [:]
                if part.isThought {
                    if let t = part.text, !t.isEmpty {
                        delta["reasoning_content"] = t
                    } else {
                        continue
                    }
                } else if let t = part.text, !t.isEmpty {
                    delta["content"] = t
                } else if let fnName = part.functionName {
                    hasToolUse = true
                    let argsData = (try? JSONSerialization.data(withJSONObject: part.functionArgs ?? [:], options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
                    let argsStr = String(data: argsData, encoding: .utf8) ?? "{}"
                    let toolId = part.functionId ?? "call_\(UUID().uuidString.prefix(12))"
                    if let sig = part.thoughtSignature {
                        ProxyTranslators.storeThoughtSignature(sig, for: toolId, namespace: namespace)
                    }
                    delta["tool_calls"] = [[
                        "index": toolIndex,
                        "id": toolId,
                        "type": "function",
                        "function": ["name": fnName, "arguments": argsStr]
                    ]]
                    toolIndex += 1
                } else {
                    continue
                }
                if !sentRole {
                    delta["role"] = "assistant"
                    sentRole = true
                }
                events.append(formatChunk(delta: delta, finishReason: nil))
            }
            return events
        }

        public func finish() -> [String] {
            if failedErrorMessage != nil { return [] }
            let reason = ProxyTranslators.mapOpenAIFinishReason(lastFinishReason, hasToolUse: hasToolUse)
            var out: [String] = []
            if !sentRole {
                sentRole = true
                out.append(formatChunk(delta: ["role": "assistant"], finishReason: reason))
            } else {
                out.append(formatChunk(delta: [:], finishReason: reason))
            }
            if inputTokens > 0 || outputTokens > 0 {
                var usageObj: [String: Any] = [
                    "prompt_tokens": inputTokens,
                    "completion_tokens": outputTokens,
                    "total_tokens": inputTokens + outputTokens
                ]
                if cacheReadTokens > 0 {
                    usageObj["prompt_tokens_details"] = ["cached_tokens": cacheReadTokens]
                }
                if reasoningTokens > 0 {
                    usageObj["completion_tokens_details"] = ["reasoning_tokens": reasoningTokens]
                }
                let usagePayload: [String: Any] = [
                    "id": completionId,
                    "object": "chat.completion.chunk",
                    "created": created,
                    "model": requestedModel,
                    "choices": [],
                    "usage": usageObj
                ]
                let data = (try? JSONSerialization.data(withJSONObject: usagePayload)) ?? Data("{}".utf8)
                out.append("data: \(String(data: data, encoding: .utf8) ?? "{}")\n\n")
            }
            out.append("data: [DONE]\n\n")
            return out
        }

        private func formatChunk(delta: [String: Any], finishReason: String?) -> String {
            let frValue: Any = finishReason ?? NSNull()
            let payload: [String: Any] = [
                "id": completionId,
                "object": "chat.completion.chunk",
                "created": created,
                "model": requestedModel,
                "choices": [[
                    "index": 0,
                    "delta": delta,
                    "finish_reason": frValue
                ]]
            ]
            let data = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
            let str = String(data: data, encoding: .utf8) ?? "{}"
            return "data: \(str)\n\n"
        }
    }

    // MARK: - Cross-Protocol Translation (Anthropic <-> OpenAI)

    /// Translates an Anthropic `/v1/messages` request into an OpenAI `/v1/chat/completions` request.
    public static func anthropicRequestToOpenAI(_ body: [String: Any], model: String, stream: Bool) -> [String: Any] {
        var systemParts: [String] = []
        var outMessages: [[String: Any]] = []

        // System prompt
        if let sysStr = body["system"] as? String, !sysStr.isEmpty {
            systemParts.append(sysStr)
        } else if let sysBlocks = body["system"] as? [[String: Any]] {
            let joined = sysBlocks.compactMap { $0["text"] as? String }.joined(separator: "\n")
            if !joined.isEmpty {
                systemParts.append(joined)
            }
        }

        let lowerModel = model.lowercased()
        let isReasoner = lowerModel.contains("reasoner") || lowerModel.contains("v4-pro")
        let unprefixedModel = lowerModel.split(separator: "/").last.map(String.init) ?? lowerModel
        let isOpenAIReasoningModel = !lowerModel.contains("deepseek") && ["o1", "o3", "o4", "gpt-5", "gpt-6", "gpt-7"].contains {
            unprefixedModel.hasPrefix($0)
        }
        var pendingMidTurnSystemTexts: [String] = []
        var pendingToolIDs: [String] = []
        var pendingUserContent: [[String: Any]] = []
        func flushUserContent() {
            if !pendingMidTurnSystemTexts.isEmpty {
                outMessages.append(["role": "user", "content": pendingMidTurnSystemTexts.joined(separator: "\n\n")])
                pendingMidTurnSystemTexts.removeAll()
            }
            if pendingUserContent.count == 1, let text = pendingUserContent[0]["text"] as? String {
                outMessages.append(["role": "user", "content": text])
            } else if !pendingUserContent.isEmpty {
                outMessages.append(["role": "user", "content": pendingUserContent])
            }
            pendingUserContent.removeAll()
        }

        let rawMessages = (body["messages"] as? [[String: Any]]) ?? []
        for msg in rawMessages {
            let role = ((msg["role"] as? String) ?? "user").lowercased()
            // Keep leading system/developer messages in position 0, and keep mid-turn system/developer
            // messages in-place as `role: "user"` so prefix caches on DeepSeek/OpenAI/OpenRouter are never busted.
            if role == "system" || role == "developer" {
                let text: String
                if let t = msg["content"] as? String {
                    text = t
                } else if let blocks = msg["content"] as? [[String: Any]] {
                    text = blocks.compactMap { $0["text"] as? String }.joined(separator: "\n")
                } else {
                    text = ""
                }
                if !text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if outMessages.isEmpty {
                        systemParts.append(text)
                    } else if !pendingToolIDs.isEmpty {
                        pendingMidTurnSystemTexts.append(text)
                    } else {
                        outMessages.append(["role": "user", "content": text])
                    }
                }
                continue
            }
            let targetRole = (role == "assistant") ? "assistant" : "user"
            if targetRole == "assistant" {
                flushUserContent()
                pendingToolIDs.removeAll()
            }
            if let text = msg["content"] as? String {
                if targetRole == "user" && !pendingToolIDs.isEmpty {
                    pendingUserContent.append(["type": "text", "text": text])
                    continue
                }
                outMessages.append(["role": targetRole, "content": text])
                continue
            }
            guard let blocks = msg["content"] as? [[String: Any]] else { continue }

            if targetRole == "assistant" {
                var textParts: [String] = []
                var thinkingParts: [String] = []
                var toolCalls: [[String: Any]] = []
                for b in blocks {
                    let bType = (b["type"] as? String) ?? ""
                    if bType == "text", let t = b["text"] as? String {
                        textParts.append(t)
                    } else if bType == "thinking", let t = b["thinking"] as? String, !t.isEmpty {
                        thinkingParts.append(t)
                    } else if bType == "tool_use" {
                        let raw = (b["id"] as? String) ?? ""
                        let id = raw.isEmpty ? "call_idx_\(outMessages.count)_\(toolCalls.count)" : raw
                        pendingToolIDs.append(id)
                        let name = (b["name"] as? String) ?? "tool"
                        let input = (b["input"] as? [String: Any]) ?? [:]
                        let argsData = (try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
                        let argsStr = String(data: argsData, encoding: .utf8) ?? "{}"
                        toolCalls.append([
                            "id": id,
                            "type": "function",
                            "function": ["name": name, "arguments": argsStr]
                        ])
                    }
                }
                let joined = textParts.joined()
                if !joined.isEmpty || !toolCalls.isEmpty || (isReasoner && !thinkingParts.isEmpty) {
                    var m: [String: Any] = ["role": "assistant"]
                    m["content"] = joined.isEmpty && !toolCalls.isEmpty ? NSNull() : joined
                    if isReasoner && (!thinkingParts.isEmpty || !toolCalls.isEmpty) {
                        m["reasoning_content"] = thinkingParts.joined()
                    }
                    if !toolCalls.isEmpty { m["tool_calls"] = toolCalls }
                    outMessages.append(m)
                }
            } else {
                // User message: emit tool_result blocks as separate `role: "tool"` messages, then user text/image
                var userContent: [[String: Any]] = []
                for b in blocks {
                    let bType = (b["type"] as? String) ?? ""
                    if bType == "tool_result" {
                        let raw = (b["tool_use_id"] as? String) ?? ""
                        let tid = raw.isEmpty ? (pendingToolIDs.first ?? "call_idx_\(outMessages.count)_0") : raw
                        pendingToolIDs.removeAll { $0 == tid }
                        let extracted = extractAnthropicToolResultContent(b["content"])
                        let isErr = (b["is_error"] as? Bool) == true
                        let trimmedLower = extracted.text.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                        let toolText: String
                        if !isErr {
                            toolText = extracted.text
                        } else if trimmedLower.isEmpty {
                            toolText = "Error: Tool execution failed"
                        } else if trimmedLower.hasPrefix("error") || trimmedLower.hasPrefix("<tool_use_error>") {
                            toolText = extracted.text
                        } else {
                            toolText = "Error: \(extracted.text)"
                        }
                        outMessages.append(["role": "tool", "tool_call_id": tid, "content": toolText])
                        for img in extracted.images {
                            if let inline = img["inlineData"] as? [String: Any],
                               let mt = inline["mimeType"] as? String,
                               let d = inline["data"] as? String {
                                userContent.append(["type": "image_url", "image_url": ["url": "data:\(mt);base64,\(d)"]])
                            }
                        }
                    } else if bType == "text", let t = b["text"] as? String {
                        userContent.append(["type": "text", "text": t])
                    } else if bType == "image",
                              let src = b["source"] as? [String: Any],
                              (src["type"] as? String) == "base64",
                              let mt = src["media_type"] as? String,
                              let data = src["data"] as? String {
                        userContent.append(["type": "image_url", "image_url": ["url": "data:\(mt);base64,\(data)"]])
                    }
                }
                // Parallel results may span multiple user turns. Keep all tool messages adjacent.
                pendingUserContent.append(contentsOf: userContent)
                if pendingToolIDs.isEmpty { flushUserContent() }
            }
        }
        flushUserContent()

        // Merge consecutive `role: "user"` messages (e.g. from in-place mid-turn system/developer conversion)
        // so strict OpenAI-compatible providers never reject alternating-role violations.
        var mergedMessages: [[String: Any]] = []
        for msg in outMessages {
            if (msg["role"] as? String) == "user",
               var last = mergedMessages.last,
               (last["role"] as? String) == "user" {
                if let prevStr = last["content"] as? String, let curStr = msg["content"] as? String {
                    last["content"] = prevStr + "\n\n" + curStr
                    mergedMessages[mergedMessages.count - 1] = last
                    continue
                }
                var combinedBlocks: [[String: Any]] = []
                if let prevStr = last["content"] as? String {
                    combinedBlocks.append(["type": "text", "text": prevStr])
                } else if let prevArr = last["content"] as? [[String: Any]] {
                    combinedBlocks.append(contentsOf: prevArr)
                }
                if let curStr = msg["content"] as? String {
                    combinedBlocks.append(["type": "text", "text": curStr])
                } else if let curArr = msg["content"] as? [[String: Any]] {
                    combinedBlocks.append(contentsOf: curArr)
                }
                last["content"] = combinedBlocks
                mergedMessages[mergedMessages.count - 1] = last
                continue
            }
            mergedMessages.append(msg)
        }
        outMessages = mergedMessages

        if !systemParts.isEmpty {
            outMessages.insert(["role": "system", "content": systemParts.joined(separator: "\n\n")], at: 0)
        }

        var req: [String: Any] = [
            "model": model,
            "messages": outMessages,
            "stream": stream
        ]
        if stream {
            req["stream_options"] = ["include_usage": true]
        }
        if let maxTokens = (body["max_tokens"] as? NSNumber)?.intValue, maxTokens > 0 {
            req[isOpenAIReasoningModel ? "max_completion_tokens" : "max_tokens"] = maxTokens
        }
        if !isReasoner && !isOpenAIReasoningModel {
            if let temp = (body["temperature"] as? NSNumber)?.doubleValue { req["temperature"] = temp }
            if let topP = (body["top_p"] as? NSNumber)?.doubleValue { req["top_p"] = topP }
        }
        // Forward reasoning_effort ONLY to known OpenAI-compatible reasoning model families
        // (non-reasoning models like gpt-4o / gpt-4.1 reject reasoning_effort with HTTP 400).
        let supportsOpenAIReasoningEffort = !lowerModel.contains("deepseek") && (
            isOpenAIReasoningModel
            || unprefixedModel.contains("codex") || unprefixedModel.contains("grok-3-mini") || unprefixedModel.contains("qwen3")
            || unprefixedModel.contains("qwq") || unprefixedModel.contains("r1") || unprefixedModel.contains("gemini-")
            || unprefixedModel.contains("claude-")
        )
        if supportsOpenAIReasoningEffort, let effort = extractRequestedEffort(from: body), effort != "none" {
            let mappedEffort: String
            switch effort {
            case "low": mappedEffort = "low"
            case "medium": mappedEffort = "medium"
            default: mappedEffort = "high"
            }
            req["reasoning_effort"] = mappedEffort
        }
        if let stops = body["stop_sequences"] as? [String], !stops.isEmpty { req["stop"] = stops }
        if let tools = body["tools"] as? [[String: Any]], !tools.isEmpty {
            let oTools: [[String: Any]] = tools.compactMap { t in
                guard let name = t["name"] as? String, !name.isEmpty else { return nil }
                var fn: [String: Any] = ["name": name]
                if let desc = t["description"] as? String { fn["description"] = desc }
                if let schema = t["input_schema"] as? [String: Any] { fn["parameters"] = schema }
                return ["type": "function", "function": fn]
            }
            if !oTools.isEmpty {
                req["tools"] = oTools
                if let tc = mapAnthropicToolChoiceForOpenAI(body["tool_choice"]) {
                    req["tool_choice"] = tc
                }
            }
        }
        return req
    }

    private static func mapAnthropicToolChoiceForOpenAI(_ raw: Any?) -> Any? {
        guard let dict = raw as? [String: Any],
              let type = (dict["type"] as? String)?.lowercased() else { return nil }
        switch type {
        case "auto": return "auto"
        case "none": return "none"
        case "any": return "required"
        case "tool":
            if let name = dict["name"] as? String, !name.isEmpty {
                return ["type": "function", "function": ["name": name]]
            }
            return "required"
        default:
            return nil
        }
    }

    private static func mapOpenAIToolChoiceForAnthropic(_ raw: Any?) -> [String: Any]? {
        if let str = raw as? String {
            switch str.lowercased() {
            case "auto": return ["type": "auto"]
            case "none": return ["type": "none"]
            case "required": return ["type": "any"]
            default: return nil
            }
        }
        if let dict = raw as? [String: Any],
           let fn = dict["function"] as? [String: Any],
           let name = fn["name"] as? String, !name.isEmpty {
            return ["type": "tool", "name": name]
        }
        return nil
    }

    /// Translates an OpenAI `/v1/chat/completions` JSON response into an Anthropic `/v1/messages` JSON response.
    public static func openAIResponseToAnthropic(_ data: Data, requestedModel: String) -> Data {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return data
        }
        if let error = upstreamError(root) { return errorResponse(error.message, anthropic: true) }
        let id = (root["id"] as? String) ?? "msg_\(UUID().uuidString.prefix(16))"
        let choices = (root["choices"] as? [[String: Any]]) ?? []
        let first = choices.first
        let msg = (first?["message"] as? [String: Any]) ?? [:]
        let finishRaw = (first?["finish_reason"] as? String) ?? "stop"

        var blocks: [[String: Any]] = []
        let reasoningText = (msg["reasoning_content"] as? String) ?? (msg["reasoning"] as? String)
        if let reasoning = reasoningText, !reasoning.isEmpty {
            blocks.append(["type": "thinking", "thinking": reasoning])
        }
        if let text = msg["content"] as? String, !text.isEmpty {
            blocks.append(["type": "text", "text": text])
        }
        var hasTools = false
        if let tcs = msg["tool_calls"] as? [[String: Any]] {
            for tc in tcs {
                hasTools = true
                let fn = (tc["function"] as? [String: Any]) ?? [:]
                let argsStr = (fn["arguments"] as? String) ?? "{}"
                let inputObj = (try? JSONSerialization.jsonObject(with: Data(argsStr.utf8)) as? [String: Any]) ?? [:]
                blocks.append([
                    "type": "tool_use",
                    "id": (tc["id"] as? String) ?? "toolu_\(UUID().uuidString.prefix(12))",
                    "name": (fn["name"] as? String) ?? "tool",
                    "input": inputObj
                ])
            }
        }
        if blocks.isEmpty { blocks.append(["type": "text", "text": ""]) }

        let usage = (root["usage"] as? [String: Any]) ?? [:]
        let totalInTok = (usage["prompt_tokens"] as? NSNumber)?.intValue ?? 0
        let outTok = (usage["completion_tokens"] as? NSNumber)?.intValue ?? 0
        let cachedTok = cachedPromptTokens(usage)

        let stopReason: String
        if finishRaw == "length" {
            stopReason = "max_tokens"
        } else if finishRaw == "content_filter" {
            stopReason = "refusal"
        } else if hasTools || finishRaw == "tool_calls" {
            stopReason = "tool_use"
        } else {
            stopReason = "end_turn"
        }

        var usageDict: [String: Any] = [
            "input_tokens": max(0, totalInTok - cachedTok),
            "output_tokens": outTok
        ]
        if cachedTok > 0 {
            usageDict["cache_read_input_tokens"] = cachedTok
        }

        let resp: [String: Any] = [
            "id": id,
            "type": "message",
            "role": "assistant",
            "model": requestedModel,
            "content": blocks,
            "stop_reason": stopReason,
            "stop_sequence": NSNull(),
            "usage": usageDict
        ]
        return (try? JSONSerialization.data(withJSONObject: resp)) ?? data
    }

    private static func anthropicToolID(_ raw: String) -> String {
        let clean = raw.filter { $0.isASCII && ($0.isLetter || $0.isNumber || $0 == "_" || $0 == "-") }
        if clean == raw && clean.count <= 64 { return clean }
        let suffix = SHA256.hash(data: Data(raw.utf8)).prefix(8).map { String(format: "%02x", $0) }.joined()
        return "\(clean.prefix(47))_\(suffix)"
    }

    /// Translates an OpenAI `/v1/chat/completions` request into an Anthropic `/v1/messages` request.
    public static func openAIRequestToAnthropic(_ body: [String: Any], model: String, stream: Bool) -> [String: Any] {
        var systemParts: [String] = []
        var outMessages: [[String: Any]] = []

        var pendingCallIDs: [String] = []
        func appendMerged(role: String, blocks: [[String: Any]]) {
            guard !blocks.isEmpty else { return }
            if var last = outMessages.last,
               (last["role"] as? String) == role,
               var existing = last["content"] as? [[String: Any]] {
                existing.append(contentsOf: blocks)
                if role == "user" {
                    existing = existing.filter { ($0["type"] as? String) == "tool_result" }
                        + existing.filter { ($0["type"] as? String) != "tool_result" }
                }
                last["content"] = existing
                outMessages[outMessages.count - 1] = last
            } else {
                outMessages.append(["role": role, "content": blocks])
            }
        }

        let rawMessages = (body["messages"] as? [[String: Any]]) ?? []
        for (messageIndex, msg) in rawMessages.enumerated() {
            let role = ((msg["role"] as? String) ?? "user").lowercased()
            if role == "system" || role == "developer" {
                let txt = extractOpenAIContentText(msg["content"])
                if !txt.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    if outMessages.isEmpty {
                        systemParts.append(txt)
                    } else {
                        appendMerged(role: "user", blocks: [["type": "text", "text": txt]])
                    }
                }
                continue
            }
            if role == "tool" {
                let raw = (msg["tool_call_id"] as? String) ?? ""
                let tid = raw.isEmpty ? (pendingCallIDs.first ?? "toolu_idx_\(messageIndex)_0") : anthropicToolID(raw)
                pendingCallIDs.removeAll { $0 == tid }
                let extracted = extractOpenAIContentAndImages(msg["content"])
                if extracted.images.isEmpty {
                    appendMerged(role: "user", blocks: [["type": "tool_result", "tool_use_id": tid, "content": extracted.text]])
                } else {
                    var contentBlocks: [[String: Any]] = []
                    if !extracted.text.isEmpty {
                        contentBlocks.append(["type": "text", "text": extracted.text])
                    }
                    for img in extracted.images {
                        if let inline = img["inlineData"] as? [String: Any],
                           let mt = inline["mimeType"] as? String,
                           let d = inline["data"] as? String {
                            contentBlocks.append(["type": "image", "source": ["type": "base64", "media_type": mt, "data": d]])
                        }
                    }
                    appendMerged(role: "user", blocks: [["type": "tool_result", "tool_use_id": tid, "content": contentBlocks]])
                }
                continue
            }

            let targetRole = (role == "assistant") ? "assistant" : "user"
            var blocks: [[String: Any]] = []
            if let text = msg["content"] as? String, !text.isEmpty {
                blocks.append(["type": "text", "text": text])
            } else if let rawBlocks = msg["content"] as? [[String: Any]] {
                for b in rawBlocks {
                    if (b["type"] as? String) == "text", let t = b["text"] as? String, !t.isEmpty {
                        blocks.append(["type": "text", "text": t])
                    } else if (b["type"] as? String) == "image_url",
                              let img = b["image_url"] as? [String: Any],
                              let url = img["url"] as? String,
                              let parsed = parseDataURI(url) {
                        blocks.append([
                            "type": "image",
                            "source": ["type": "base64", "media_type": parsed.mimeType, "data": parsed.base64]
                        ])
                    }
                }
            }
            if let tcs = msg["tool_calls"] as? [[String: Any]] {
                for (index, tc) in tcs.enumerated() {
                    let raw = (tc["id"] as? String) ?? ""
                    let tid = raw.isEmpty ? "toolu_idx_\(messageIndex)_\(index)" : anthropicToolID(raw)
                    pendingCallIDs.append(tid)
                    let fn = (tc["function"] as? [String: Any]) ?? [:]
                    let argsStr = (fn["arguments"] as? String) ?? "{}"
                    let inputObj = (try? JSONSerialization.jsonObject(with: Data(argsStr.utf8)) as? [String: Any]) ?? [:]
                    blocks.append([
                        "type": "tool_use",
                        "id": tid,
                        "name": (fn["name"] as? String) ?? "tool",
                        "input": inputObj
                    ])
                }
            }
            if !blocks.isEmpty {
                appendMerged(role: targetRole, blocks: blocks)
            }
        }
        if (outMessages.first?["role"] as? String) != "user" {
            outMessages.insert(["role": "user", "content": [["type": "text", "text": "..."]]], at: 0)
        }

        let maxTokens = (body["max_completion_tokens"] as? NSNumber)?.intValue
            ?? (body["max_tokens"] as? NSNumber)?.intValue
            ?? 4096
        var req: [String: Any] = [
            "model": model,
            "max_tokens": max(1, maxTokens),
            "messages": outMessages,
            "stream": stream
        ]
        if !systemParts.isEmpty {
            req["system"] = systemParts.joined(separator: "\n\n")
        }
        if let effort = extractRequestedEffort(from: body) {
            if effort == "none" {
                req["thinking"] = ["type": "disabled"]
            } else {
                let mappedEffort: String
                switch effort {
                case "low": mappedEffort = "low"
                case "medium": mappedEffort = "medium"
                case "high": mappedEffort = "high"
                default: mappedEffort = "max"
                }
                req["output_config"] = ["effort": mappedEffort]
            }
        }
        if let temp = (body["temperature"] as? NSNumber)?.doubleValue {
            req["temperature"] = temp
        } else if let topP = (body["top_p"] as? NSNumber)?.doubleValue {
            req["top_p"] = topP
        }
        if let stopStr = body["stop"] as? String, !stopStr.isEmpty {
            req["stop_sequences"] = [stopStr]
        } else if let stops = body["stop"] as? [String], !stops.isEmpty {
            req["stop_sequences"] = stops
        }
        if let tools = body["tools"] as? [[String: Any]], !tools.isEmpty {
            let aTools: [[String: Any]] = tools.compactMap { t in
                guard let fn = t["function"] as? [String: Any],
                      let name = fn["name"] as? String, !name.isEmpty else { return nil }
                var schema = (fn["parameters"] as? [String: Any]) ?? [:]
                if schema["type"] == nil { schema["type"] = "object" }
                if schema["properties"] == nil { schema["properties"] = [String: Any]() }
                var out: [String: Any] = ["name": name, "input_schema": schema]
                if let desc = fn["description"] as? String { out["description"] = desc }
                return out
            }
            if !aTools.isEmpty {
                req["tools"] = aTools
                if let tc = mapOpenAIToolChoiceForAnthropic(body["tool_choice"]) {
                    req["tool_choice"] = tc
                }
            }
        }
        return req
    }

    /// Translates an Anthropic `/v1/messages` JSON response into an OpenAI `/v1/chat/completions` JSON response.
    public static func anthropicResponseToOpenAI(_ data: Data, requestedModel: String) -> Data {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return data
        }
        if let error = upstreamError(root) { return errorResponse(error.message, anthropic: false) }
        let id = (root["id"] as? String) ?? "chatcmpl-\(UUID().uuidString.prefix(16))"
        let blocks = (root["content"] as? [[String: Any]]) ?? []
        var textParts: [String] = []
        var thoughtParts: [String] = []
        var toolCalls: [[String: Any]] = []

        for b in blocks {
            let bType = (b["type"] as? String) ?? ""
            if bType == "text", let t = b["text"] as? String {
                textParts.append(t)
            } else if bType == "thinking", let t = b["thinking"] as? String {
                thoughtParts.append(t)
            } else if bType == "tool_use" {
                let inputObj = (b["input"] as? [String: Any]) ?? [:]
                let argsData = (try? JSONSerialization.data(withJSONObject: inputObj, options: [.sortedKeys, .withoutEscapingSlashes])) ?? Data("{}".utf8)
                let argsStr = String(data: argsData, encoding: .utf8) ?? "{}"
                toolCalls.append([
                    "id": (b["id"] as? String) ?? "call_\(UUID().uuidString.prefix(12))",
                    "type": "function",
                    "function": [
                        "name": (b["name"] as? String) ?? "tool",
                        "arguments": argsStr
                    ]
                ])
            }
        }

        var message: [String: Any] = ["role": "assistant"]
        let joined = textParts.joined()
        message["content"] = joined.isEmpty && !toolCalls.isEmpty ? NSNull() : joined
        if !thoughtParts.isEmpty { message["reasoning_content"] = thoughtParts.joined() }
        if !toolCalls.isEmpty { message["tool_calls"] = toolCalls }

        let stopRaw = (root["stop_reason"] as? String) ?? "end_turn"
        let finishReason: String
        if stopRaw == "max_tokens" {
            finishReason = "length"
        } else if stopRaw == "refusal" {
            finishReason = "content_filter"
        } else if !toolCalls.isEmpty || stopRaw == "tool_use" {
            finishReason = "tool_calls"
        } else {
            finishReason = "stop"
        }

        let usage = (root["usage"] as? [String: Any]) ?? [:]
        let baseInTok = (usage["input_tokens"] as? NSNumber)?.intValue ?? 0
        let cacheReadTok = (usage["cache_read_input_tokens"] as? NSNumber)?.intValue ?? 0
        let cacheWriteTok = (usage["cache_creation_input_tokens"] as? NSNumber)?.intValue ?? 0
        let totalPromptTok = baseInTok + cacheReadTok + cacheWriteTok
        let outTok = (usage["output_tokens"] as? NSNumber)?.intValue ?? 0

        var usageObj: [String: Any] = [
            "prompt_tokens": totalPromptTok,
            "completion_tokens": outTok,
            "total_tokens": totalPromptTok + outTok
        ]
        if cacheReadTok > 0 {
            usageObj["prompt_tokens_details"] = ["cached_tokens": cacheReadTok]
        }

        let resp: [String: Any] = [
            "id": id,
            "object": "chat.completion",
            "created": Int(Date().timeIntervalSince1970),
            "model": requestedModel,
            "choices": [[
                "index": 0,
                "message": message,
                "finish_reason": finishReason
            ]],
            "usage": usageObj
        ]
        return (try? JSONSerialization.data(withJSONObject: resp)) ?? data
    }

    /// Converts OpenAI SSE JSON chunks into Anthropic SSE events.
    public final class OpenAIToAnthropicSSEConverter {
        private struct PendingTool {
            var id: String
            var name: String
            var args: String
        }

        private let requestedModel: String
        private let messageId: String
        private var started = false
        private var blockIndex = 0
        private var openBlockType: String? = nil
        private var pendingTools: [Int: PendingTool] = [:]
        private var pendingToolOrder: [Int] = []
        private var activeSlotByRawIndex: [Int: Int] = [:]
        private var slotById: [String: Int] = [:]
        private var nextSyntheticToolSlot = 1000
        private var hasToolUse = false
        private var finishReason = "end_turn"
        private var inputTokens = 0
        private var outputTokens = 0
        private var cachedInputTokens = 0
        public private(set) var failedErrorMessage: String? = nil

        public init(requestedModel: String, messageId: String = "msg_\(UUID().uuidString.prefix(16))") {
            self.requestedModel = requestedModel
            self.messageId = messageId
        }

        public private(set) var sawTerminal = false

        public func processOpenAIChunk(_ data: Data) -> [String] {
            if failedErrorMessage != nil { return [] }
            if data == Data("[DONE]".utf8) { sawTerminal = true; return [] }
            guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                failedErrorMessage = "Malformed OpenAI SSE JSON"
                return []
            }

            if let errObj = root["error"], !(errObj is NSNull) {
                let msg: String
                if let errDict = errObj as? [String: Any], let m = errDict["message"] as? String, !m.isEmpty {
                    msg = m
                } else if let s = errObj as? String, !s.isEmpty {
                    msg = s
                } else {
                    msg = "Upstream streaming error"
                }
                failedErrorMessage = msg
                return [sse("error", [
                    "type": "error",
                    "error": ["type": "api_error", "message": msg]
                ])]
            }

            if let usage = root["usage"] as? [String: Any] {
                if let inp = (usage["prompt_tokens"] as? NSNumber)?.intValue, inp > 0 {
                    inputTokens = max(inputTokens, inp)
                }
                if let out = (usage["completion_tokens"] as? NSNumber)?.intValue, out > 0 {
                    outputTokens = max(outputTokens, out)
                }
                cachedInputTokens = max(cachedInputTokens, cachedPromptTokens(usage))
            }
            let choices = (root["choices"] as? [[String: Any]]) ?? []
            guard let first = choices.first else { return [] }
            let fr = (first["finish_reason"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            if !fr.isEmpty {
                sawTerminal = true
                if fr == "length" { finishReason = "max_tokens" }
                else if fr == "content_filter" { finishReason = "refusal" }
                else if fr == "tool_calls" { finishReason = "tool_use" }
                else { finishReason = "end_turn" }
            }
            let delta = (first["delta"] as? [String: Any]) ?? [:]
            var events: [String] = []
            ensureStarted(&events, id: root["id"] as? String)

            let reasoningText = (delta["reasoning_content"] as? String) ?? (delta["reasoning"] as? String)
            if let reasoning = reasoningText, !reasoning.isEmpty {
                if openBlockType != "thinking" {
                    closeCurrent(&events)
                    openBlockType = "thinking"
                    events.append(sse("content_block_start", ["type": "content_block_start", "index": blockIndex, "content_block": ["type": "thinking", "thinking": ""]]))
                }
                events.append(sse("content_block_delta", ["type": "content_block_delta", "index": blockIndex, "delta": ["type": "thinking_delta", "thinking": reasoning]]))
            }

            if let text = delta["content"] as? String, !text.isEmpty {
                if openBlockType != "text" {
                    closeCurrent(&events)
                    openBlockType = "text"
                    events.append(sse("content_block_start", ["type": "content_block_start", "index": blockIndex, "content_block": ["type": "text", "text": ""]]))
                }
                events.append(sse("content_block_delta", ["type": "content_block_delta", "index": blockIndex, "delta": ["type": "text_delta", "text": text]]))
            }

            if let tcs = delta["tool_calls"] as? [[String: Any]] {
                closeCurrent(&events)
                for tc in tcs {
                    hasToolUse = true
                    let rawIdx = (tc["index"] as? NSNumber)?.intValue
                    let incomingId = (tc["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                    let nonEmptyId = (incomingId?.isEmpty == false) ? incomingId : nil
                    let fn = (tc["function"] as? [String: Any]) ?? [:]

                    let slot: Int
                    if let id = nonEmptyId, let existing = slotById[id] {
                        slot = existing
                    } else if let idx = rawIdx {
                        if let active = activeSlotByRawIndex[idx] {
                            slot = nonEmptyId != nil && pendingTools[active]?.id != nonEmptyId ? allocateToolSlot() : active
                        } else {
                            slot = pendingTools[idx] == nil ? idx : allocateToolSlot()
                        }
                    } else if nonEmptyId == nil, let last = pendingToolOrder.last {
                        slot = last
                    } else {
                        slot = allocateToolSlot()
                    }
                    if let id = nonEmptyId { slotById[id] = slot }
                    if let idx = rawIdx { activeSlotByRawIndex[idx] = slot }

                    if pendingTools[slot] == nil {
                        let tid = nonEmptyId ?? "toolu_\(UUID().uuidString.prefix(12))"
                        let name = (fn["name"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "tool"
                        pendingTools[slot] = PendingTool(id: tid, name: name, args: "")
                        pendingToolOrder.append(slot)
                    } else {
                        if let tid = nonEmptyId {
                            pendingTools[slot]?.id = tid
                        }
                        if let name = fn["name"] as? String, !name.isEmpty {
                            pendingTools[slot]?.name = name
                        }
                    }
                    if let argsDelta = fn["arguments"] as? String, !argsDelta.isEmpty {
                        pendingTools[slot]?.args += argsDelta
                    }
                }
            }
            if !fr.isEmpty {
                flushPendingTools(&events)
            }
            return events
        }

        public func finish() -> [String] {
            if failedErrorMessage != nil { return [] }
            var events: [String] = []
            ensureStarted(&events, id: nil)
            closeCurrent(&events)
            flushPendingTools(&events)
            let stop: String
            if finishReason == "max_tokens" || finishReason == "refusal" {
                stop = finishReason
            } else if hasToolUse {
                stop = "tool_use"
            } else {
                stop = finishReason
            }
            var usageDict: [String: Any] = ["output_tokens": outputTokens]
            if inputTokens > 0 {
                usageDict["input_tokens"] = max(0, inputTokens - cachedInputTokens)
            }
            if cachedInputTokens > 0 {
                usageDict["cache_read_input_tokens"] = cachedInputTokens
            }
            events.append(sse("message_delta", [
                "type": "message_delta",
                "delta": ["stop_reason": stop, "stop_sequence": NSNull()],
                "usage": usageDict
            ]))
            events.append(sse("message_stop", ["type": "message_stop"]))
            return events
        }

        private func allocateToolSlot() -> Int {
            while pendingTools[nextSyntheticToolSlot] != nil { nextSyntheticToolSlot += 1 }
            defer { nextSyntheticToolSlot += 1 }
            return nextSyntheticToolSlot
        }

        private func flushPendingTools(_ events: inout [String]) {
            guard !pendingToolOrder.isEmpty else { return }
            closeCurrent(&events)
            for idx in pendingToolOrder {
                guard let tool = pendingTools[idx] else { continue }
                events.append(sse("content_block_start", [
                    "type": "content_block_start",
                    "index": blockIndex,
                    "content_block": ["type": "tool_use", "id": tool.id, "name": tool.name, "input": [String: Any]()]
                ]))
                let argsPayload = tool.args.isEmpty ? "{}" : tool.args
                events.append(sse("content_block_delta", [
                    "type": "content_block_delta",
                    "index": blockIndex,
                    "delta": ["type": "input_json_delta", "partial_json": argsPayload]
                ]))
                events.append(sse("content_block_stop", ["type": "content_block_stop", "index": blockIndex]))
                blockIndex += 1
            }
            pendingTools.removeAll()
            pendingToolOrder.removeAll()
            activeSlotByRawIndex.removeAll()
            slotById.removeAll()
        }

        private func ensureStarted(_ events: inout [String], id: String?) {
            guard !started else { return }
            started = true
            var usage = ["input_tokens": max(0, inputTokens - cachedInputTokens), "output_tokens": 0]
            if cachedInputTokens > 0 { usage["cache_read_input_tokens"] = cachedInputTokens }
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
                    "usage": usage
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

    /// Converts Anthropic SSE JSON payloads into OpenAI `chat.completion.chunk` SSE events.
    public final class AnthropicToOpenAISSEConverter {
        private let requestedModel: String
        private let completionId: String
        private let created: Int
        private var sentRole = false
        private var toolIndex = -1
        private var inToolBlock = false
        private var activeToolHasArgs = false
        private var hasToolUse = false
        private var finishReason = "stop"
        private var inputTokens = 0
        private var cacheReadTokens = 0
        private var cacheWriteTokens = 0
        private var outputTokens = 0
        public private(set) var failedErrorMessage: String? = nil

        public init(requestedModel: String, completionId: String = "chatcmpl-\(UUID().uuidString.prefix(16))") {
            self.requestedModel = requestedModel
            self.completionId = completionId
            self.created = Int(Date().timeIntervalSince1970)
        }

        public private(set) var sawTerminal = false

        public func processAnthropicChunk(_ data: Data) -> [String] {
            if failedErrorMessage != nil { return [] }
            guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                failedErrorMessage = "Malformed Anthropic SSE JSON"
                return []
            }
            guard let type = root["type"] as? String else { return [] }
            switch type {
            case "message_stop":
                sawTerminal = true
                return []
            case "error":
                let errDict = root["error"] as? [String: Any]
                let msg = (errDict?["message"] as? String) ?? "Upstream streaming error"
                failedErrorMessage = msg
                let payload: [String: Any] = ["error": ["message": msg, "type": "proxy_error"]]
                let d = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{\"error\":{\"message\":\"Upstream streaming error\"}}".utf8)
                return ["data: \(String(data: d, encoding: .utf8) ?? "{}")\n\n", "data: [DONE]\n\n"]
            case "message_start":
                if let msg = root["message"] as? [String: Any],
                   let u = msg["usage"] as? [String: Any] {
                    if let inp = (u["input_tokens"] as? NSNumber)?.intValue { inputTokens = max(inputTokens, inp) }
                    if let cr = (u["cache_read_input_tokens"] as? NSNumber)?.intValue { cacheReadTokens = max(cacheReadTokens, cr) }
                    if let cw = (u["cache_creation_input_tokens"] as? NSNumber)?.intValue { cacheWriteTokens = max(cacheWriteTokens, cw) }
                    if let out = (u["output_tokens"] as? NSNumber)?.intValue { outputTokens = max(outputTokens, out) }
                }
                return []
            case "content_block_start":
                if let cb = root["content_block"] as? [String: Any], (cb["type"] as? String) == "tool_use" {
                    hasToolUse = true
                    inToolBlock = true
                    var arguments = ""
                    if let input = cb["input"] as? [String: Any], !input.isEmpty,
                       let data = try? JSONSerialization.data(withJSONObject: input, options: [.sortedKeys, .withoutEscapingSlashes]) {
                        arguments = String(decoding: data, as: UTF8.self)
                    }
                    activeToolHasArgs = !arguments.isEmpty
                    toolIndex += 1
                    var delta: [String: Any] = [
                        "tool_calls": [[
                            "index": toolIndex,
                            "id": (cb["id"] as? String) ?? "call_\(UUID().uuidString.prefix(12))",
                            "type": "function",
                            "function": ["name": (cb["name"] as? String) ?? "tool", "arguments": arguments]
                        ]]
                    ]
                    if !sentRole { delta["role"] = "assistant"; sentRole = true }
                    return [chunk(delta: delta, finishReason: nil)]
                }
                return []
            case "content_block_delta":
                guard let d = root["delta"] as? [String: Any], let dType = d["type"] as? String else { return [] }
                var delta: [String: Any] = [:]
                if dType == "text_delta", let t = d["text"] as? String {
                    delta["content"] = t
                } else if dType == "thinking_delta", let t = d["thinking"] as? String {
                    delta["reasoning_content"] = t
                } else if dType == "input_json_delta", let pj = d["partial_json"] as? String {
                    if !pj.isEmpty { activeToolHasArgs = true }
                    delta["tool_calls"] = [[
                        "index": max(0, toolIndex),
                        "function": ["arguments": pj]
                    ]]
                } else {
                    return []
                }
                if !sentRole { delta["role"] = "assistant"; sentRole = true }
                return [chunk(delta: delta, finishReason: nil)]
            case "content_block_stop":
                if inToolBlock {
                    inToolBlock = false
                    if !activeToolHasArgs {
                        let delta: [String: Any] = [
                            "tool_calls": [[
                                "index": max(0, toolIndex),
                                "function": ["arguments": "{}"]
                            ]]
                        ]
                        return [chunk(delta: delta, finishReason: nil)]
                    }
                }
                return []
            case "message_delta":
                if let d = root["delta"] as? [String: Any], let sr = d["stop_reason"] as? String {
                    if sr == "max_tokens" { finishReason = "length" }
                    else if sr == "refusal" { finishReason = "content_filter" }
                    else if sr == "tool_use" { finishReason = "tool_use" }
                    else { finishReason = "stop" }
                }
                if let u = root["usage"] as? [String: Any] {
                    if let inp = (u["input_tokens"] as? NSNumber)?.intValue { inputTokens = max(inputTokens, inp) }
                    if let cr = (u["cache_read_input_tokens"] as? NSNumber)?.intValue { cacheReadTokens = max(cacheReadTokens, cr) }
                    if let cw = (u["cache_creation_input_tokens"] as? NSNumber)?.intValue { cacheWriteTokens = max(cacheWriteTokens, cw) }
                    if let out = (u["output_tokens"] as? NSNumber)?.intValue { outputTokens = max(outputTokens, out) }
                }
                return []
            default:
                return []
            }
        }

        public func finish() -> [String] {
            if failedErrorMessage != nil { return [] }
            let fr: String
            if finishReason == "length" || finishReason == "content_filter" {
                fr = finishReason
            } else if hasToolUse || finishReason == "tool_use" {
                fr = "tool_calls"
            } else {
                fr = finishReason
            }
            var finishDelta: [String: Any] = [:]
            if !sentRole { finishDelta["role"] = "assistant"; sentRole = true }
            var out: [String] = [chunk(delta: finishDelta, finishReason: fr)]
            let totalPrompt = inputTokens + cacheReadTokens + cacheWriteTokens
            if totalPrompt > 0 || outputTokens > 0 {
                var usageObj: [String: Any] = [
                    "prompt_tokens": totalPrompt,
                    "completion_tokens": outputTokens,
                    "total_tokens": totalPrompt + outputTokens
                ]
                if cacheReadTokens > 0 {
                    usageObj["prompt_tokens_details"] = ["cached_tokens": cacheReadTokens]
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

    // MARK: - Internal Helpers

    private struct ParsedPart {
        let isThought: Bool
        let text: String?
        let functionId: String?
        let functionName: String?
        let functionArgs: [String: Any]?
        let thoughtSignature: String?
    }

    public static let geminiSkipThoughtSignatureSentinel = "skip_thought_signature_validator"

    private final class ThoughtSignatureStore: @unchecked Sendable {
        private let lock = NSLock()
        private struct Key: Hashable { let namespace: String; let id: String }
        private var cache: [Key: (sig: String, updatedAt: Date)] = [:]

        func store(_ signature: String, for callId: String, namespace: String) {
            let trimmedSig = signature.trimmingCharacters(in: .whitespacesAndNewlines)
            let trimmedId = callId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedSig.isEmpty, !trimmedId.isEmpty else { return }
            let now = Date()
            let cutoff = now.addingTimeInterval(-3600)
            lock.withLock {
                cache[Key(namespace: namespace, id: trimmedId)] = (trimmedSig, now)
                if cache.count > 512 {
                    cache = cache.filter { $0.value.updatedAt >= cutoff }
                    if cache.count > 512 {
                        let sorted = cache.sorted { $0.value.updatedAt > $1.value.updatedAt }
                        cache = Dictionary(uniqueKeysWithValues: sorted.prefix(384).map { ($0.key, $0.value) })
                    }
                }
            }
        }

        func lookup(for callId: String, namespace: String) -> String? {
            let trimmedId = callId.trimmingCharacters(in: .whitespacesAndNewlines)
            guard !trimmedId.isEmpty else { return nil }
            let cutoff = Date().addingTimeInterval(-3600)
            return lock.withLock {
                let key = Key(namespace: namespace, id: trimmedId)
                guard let entry = cache[key] else { return nil }
                if entry.updatedAt < cutoff {
                    cache.removeValue(forKey: key)
                    return nil
                }
                return entry.sig
            }
        }
    }

    private static let thoughtSignatures = ThoughtSignatureStore()

    public static func storeThoughtSignature(_ signature: String, for callId: String, namespace: String = "") {
        thoughtSignatures.store(signature, for: callId, namespace: namespace)
    }

    public static func lookupThoughtSignature(for callId: String, namespace: String = "") -> String? {
        thoughtSignatures.lookup(for: callId, namespace: namespace)
    }

    private struct ParsedAntigravityResponse {
        let responseId: String?
        let parts: [ParsedPart]
        let finishReason: String?
        let inputTokens: Int
        let outputTokens: Int
        let cacheReadTokens: Int
        let reasoningTokens: Int
        let errorMessage: String?
        let errorCode: Int?
    }

    private static func cachedPromptTokens(_ usage: [String: Any]) -> Int {
        let details = usage["prompt_tokens_details"] as? [String: Any]
        return max((details?["cached_tokens"] as? NSNumber)?.intValue ?? 0,
                   (usage["prompt_cache_hit_tokens"] as? NSNumber)?.intValue ?? 0)
    }

    static func upstreamError(_ root: [String: Any]) -> (message: String, code: Int?, status: String?)? {
        for envelope in [root, root["response"] as? [String: Any] ?? [:]] {
            let raw = envelope["error"]
            guard (raw != nil && !(raw is NSNull)) || (envelope["type"] as? String) == "error" else { continue }
            let error = raw as? [String: Any] ?? envelope
            let status = error["status"] as? String
            let code = (error["code"] as? NSNumber)?.intValue ?? (error["code"] as? String).flatMap(Int.init)
            let message = (error["message"] as? String) ?? (raw as? String) ?? status ?? "Upstream error"
            return (message, code, status)
        }
        return nil
    }

    private static func errorResponse(_ message: String, anthropic: Bool) -> Data {
        var envelope: [String: Any] = ["error": ["type": anthropic ? "api_error" : "proxy_error", "message": message]]
        if anthropic { envelope["type"] = "error" }
        return (try? JSONSerialization.data(withJSONObject: envelope)) ?? Data()
    }

    static func antigravityTerminalReason(_ root: [String: Any]) -> String? {
        let response = root["response"] as? [String: Any] ?? root
        let candidate = (response["candidates"] as? [[String: Any]])?.first
        let feedback = response["promptFeedback"] as? [String: Any]
        if let raw = candidate?["finishReason"] as? String {
            let reason = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            if isRefusalOrSafetyFinishReason(reason) || ["STOP", "STOP_SEQUENCE", "MAX_TOKENS", "OTHER", "LANGUAGE",
                                                       "NO_IMAGE", "IMAGE_OTHER", "TOO_MANY_TOOL_CALLS"].contains(reason) {
                return reason
            }
        }
        if let raw = feedback?["blockReason"] as? String {
            let block = raw.trimmingCharacters(in: .whitespacesAndNewlines).uppercased()
            if isRefusalOrSafetyFinishReason(block) || block == "OTHER" { return "SAFETY" }
        }
        return nil
    }

    private static func extractAntigravityParts(_ data: Data, lastThoughtSignature: inout String?) -> ParsedAntigravityResponse {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            return ParsedAntigravityResponse(responseId: nil, parts: [], finishReason: nil, inputTokens: 0, outputTokens: 0, cacheReadTokens: 0, reasoningTokens: 0, errorMessage: "Malformed Antigravity JSON", errorCode: 502)
        }
        if let error = upstreamError(root) {
            return ParsedAntigravityResponse(responseId: nil, parts: [], finishReason: nil, inputTokens: 0, outputTokens: 0, cacheReadTokens: 0, reasoningTokens: 0, errorMessage: error.message, errorCode: error.code)
        }
        let resp = (root["response"] as? [String: Any]) ?? root
        let responseId = resp["responseId"] as? String
        let usage = resp["usageMetadata"] as? [String: Any]
        let inTok = (usage?["promptTokenCount"] as? NSNumber)?.intValue ?? 0
        let candTok = (usage?["candidatesTokenCount"] as? NSNumber)?.intValue ?? 0
        let thoughtTok = (usage?["thoughtsTokenCount"] as? NSNumber)?.intValue ?? 0
        let totalTok = (usage?["totalTokenCount"] as? NSNumber)?.intValue
        let cacheTok = (usage?["cachedContentTokenCount"] as? NSNumber)?.intValue ?? 0

        let outTok: Int
        if thoughtTok > 0 {
            if let totalTok, inTok > 0, (inTok + candTok) == totalTok {
                outTok = candTok
            } else {
                outTok = candTok + thoughtTok
            }
        } else {
            outTok = candTok
        }

        var parts: [ParsedPart] = []
        let finishReason = antigravityTerminalReason(root)

        if let candidates = resp["candidates"] as? [[String: Any]], let first = candidates.first {
            if let content = first["content"] as? [String: Any],
               let rawParts = content["parts"] as? [[String: Any]] {
                for p in rawParts {
                    let isThought = (p["thought"] as? Bool) == true
                    let thoughtSig = (p["thoughtSignature"] as? String) ?? (p["thought_signature"] as? String)
                    if let thoughtSig, !thoughtSig.isEmpty { lastThoughtSignature = thoughtSig }
                    if let text = p["text"] as? String {
                        parts.append(ParsedPart(isThought: isThought, text: text, functionId: nil, functionName: nil, functionArgs: nil, thoughtSignature: thoughtSig))
                    } else if let fc = p["functionCall"] as? [String: Any],
                              let name = fc["name"] as? String {
                        let rawId = (fc["id"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines)
                        let cleanId = (rawId?.isEmpty == false) ? rawId : nil
                        parts.append(ParsedPart(
                            isThought: false,
                            text: nil,
                            functionId: cleanId,
                            functionName: name,
                            functionArgs: fc["args"] as? [String: Any],
                            thoughtSignature: lastThoughtSignature
                        ))
                    }
                }
            }
        }
        return ParsedAntigravityResponse(
            responseId: responseId,
            parts: parts,
            finishReason: finishReason,
            inputTokens: inTok,
            outputTokens: outTok,
            cacheReadTokens: cacheTok,
            reasoningTokens: thoughtTok,
            errorMessage: nil,
            errorCode: nil
        )
    }

    private static func wrapV1Internal(inner: [String: Any], model: String, projectId: String?) -> [String: Any] {
        var envelope: [String: Any] = [
            "model": model,
            "userAgent": "antigravity",
            "requestType": "agent",
            "requestId": "agent/\(Int64(Date().timeIntervalSince1970 * 1000))/\(UUID().uuidString.prefix(8).lowercased())",
            "request": inner
        ]
        if let pid = projectId?.trimmingCharacters(in: .whitespacesAndNewlines), !pid.isEmpty {
            envelope["project"] = pid
        } else {
            envelope["project"] = "aicode-consumers"
        }
        return envelope
    }

    private static func isRefusalOrSafetyFinishReason(_ upper: String) -> Bool {
        switch upper {
        case "SAFETY", "RECITATION", "BLOCKLIST", "PROHIBITED_CONTENT",
             "SPII", "IMAGE_SAFETY", "IMAGE_PROHIBITED_CONTENT", "IMAGE_RECITATION", "MODEL_ARMOR",
             "MALFORMED_FUNCTION_CALL", "UNEXPECTED_TOOL_CALL":
            return true
        default:
            return false
        }
    }

    private static func mapAnthropicStopReason(_ finishReason: String?, hasToolUse: Bool) -> String {
        let upper = (finishReason ?? "").uppercased()
        if upper == "MAX_TOKENS" { return "max_tokens" }
        if isRefusalOrSafetyFinishReason(upper) { return "refusal" }
        if hasToolUse { return "tool_use" }
        if upper == "STOP_SEQUENCE" { return "stop_sequence" }
        return "end_turn"
    }

    private static func mapOpenAIFinishReason(_ finishReason: String?, hasToolUse: Bool) -> String {
        let upper = (finishReason ?? "").uppercased()
        if upper == "MAX_TOKENS" { return "length" }
        if isRefusalOrSafetyFinishReason(upper) { return "content_filter" }
        if hasToolUse { return "tool_calls" }
        return "stop"
    }

    private static func mapAnthropicToolChoiceForGemini(_ raw: Any?) -> [String: Any]? {
        guard let dict = raw as? [String: Any],
              let type = (dict["type"] as? String)?.lowercased() else { return nil }
        switch type {
        case "auto": return ["mode": "AUTO"]
        case "none": return ["mode": "NONE"]
        case "any": return ["mode": "ANY"]
        case "tool":
            if let name = dict["name"] as? String, !name.isEmpty {
                return ["mode": "ANY", "allowedFunctionNames": [name]]
            }
            return ["mode": "ANY"]
        default:
            return nil
        }
    }

    private static func mapOpenAIToolChoiceForGemini(_ raw: Any?) -> [String: Any]? {
        if let str = raw as? String {
            switch str.lowercased() {
            case "auto": return ["mode": "AUTO"]
            case "none": return ["mode": "NONE"]
            case "required": return ["mode": "ANY"]
            default: return nil
            }
        }
        if let dict = raw as? [String: Any],
           let fn = dict["function"] as? [String: Any],
           let name = fn["name"] as? String, !name.isEmpty {
            return ["mode": "ANY", "allowedFunctionNames": [name]]
        }
        return nil
    }

    private static func extractAnthropicToolResultText(_ content: Any?) -> String {
        extractAnthropicToolResultContent(content).text
    }

    private static func extractAnthropicToolResultContent(_ content: Any?) -> (text: String, images: [[String: Any]]) {
        if let s = content as? String { return (s, []) }
        guard let blocks = content as? [[String: Any]] else { return ("", []) }
        var texts: [String] = []
        var images: [[String: Any]] = []
        for b in blocks {
            if let t = b["text"] as? String {
                texts.append(t)
            } else if (b["type"] as? String) == "image",
                      let src = b["source"] as? [String: Any],
                      (src["type"] as? String) == "base64",
                      let mediaType = src["media_type"] as? String,
                      let data = src["data"] as? String {
                images.append(["inlineData": ["mimeType": mediaType, "data": data]])
            }
        }
        return (texts.joined(separator: "\n"), images)
    }

    private static func extractOpenAIContentAndImages(_ content: Any?) -> (text: String, images: [[String: Any]]) {
        if let s = content as? String { return (s, []) }
        guard let blocks = content as? [[String: Any]] else { return ("", []) }
        var texts: [String] = []
        var images: [[String: Any]] = []
        for b in blocks {
            if let t = b["text"] as? String {
                texts.append(t)
            } else if (b["type"] as? String) == "image_url",
                      let imgObj = b["image_url"] as? [String: Any],
                      let urlStr = imgObj["url"] as? String,
                      let parsed = parseDataURI(urlStr) {
                images.append(["inlineData": ["mimeType": parsed.mimeType, "data": parsed.base64]])
            }
        }
        return (texts.joined(separator: "\n"), images)
    }

    private static func extractOpenAIContentText(_ content: Any?) -> String {
        extractOpenAIContentAndImages(content).text
    }

    private static func parseDataURI(_ uri: String) -> (mimeType: String, base64: String)? {
        guard uri.lowercased().hasPrefix("data:"), let comma = uri.firstIndex(of: ",") else { return nil }
        let meta = String(uri[uri.index(uri.startIndex, offsetBy: 5)..<comma])
        guard meta.lowercased().contains(";base64") else { return nil }
        let base64 = String(uri[uri.index(after: comma)...])
        let rawMime = meta.components(separatedBy: ";").first?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        let mime = rawMime.isEmpty ? "image/png" : rawMime
        return (mime, base64)
    }

    private static func appendContent(_ contents: inout [[String: Any]], role: String, parts: [[String: Any]]) {
        if var last = contents.last, (last["role"] as? String) == role,
           var lastParts = last["parts"] as? [[String: Any]] {
            // Keep functionResponse parts before trailing text (e.g. mid-turn system notes) when following functionCall
            let incomingHasFR = parts.contains(where: { $0["functionResponse"] != nil })
            if role == "user" && incomingHasFR && contents.count >= 2,
               let prevParts = contents[contents.count - 2]["parts"] as? [[String: Any]],
               prevParts.contains(where: { $0["functionCall"] != nil }) {
                let combined = lastParts + parts
                lastParts = combined.filter { $0["functionResponse"] != nil } + combined.filter { $0["functionResponse"] == nil }
            } else {
                lastParts.append(contentsOf: parts)
            }
            last["parts"] = lastParts
            contents[contents.count - 1] = last
        } else {
            contents.append(["role": role, "parts": parts])
        }
    }
}
