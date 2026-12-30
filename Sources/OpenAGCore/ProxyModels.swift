import Foundation

// MARK: - Proxy Configuration Models

public enum ProviderProtocol: String, Codable, CaseIterable, Identifiable, Sendable {
    case openai = "openai"
    case anthropic = "anthropic"

    public var id: String { rawValue }

    public var displayName: String {
        switch self {
        case .openai: return "OpenAI-compatible"
        case .anthropic: return "Anthropic-compatible"
        }
    }
}

public struct CustomAPIProvider: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var name: String
    public var protocolKind: ProviderProtocol
    public var baseURL: String
    public var apiKey: String
    public var defaultModel: String
    public var models: [String]
    public var enabled: Bool

    public init(
        id: String = UUID().uuidString.lowercased(),
        name: String,
        protocolKind: ProviderProtocol = .openai,
        baseURL: String,
        apiKey: String = "",
        defaultModel: String = "",
        models: [String] = [],
        enabled: Bool = true
    ) {
        self.id = id
        self.name = name
        self.protocolKind = protocolKind
        self.baseURL = baseURL
        self.apiKey = apiKey
        self.defaultModel = defaultModel
        self.models = models
        self.enabled = enabled
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(String.self, forKey: .id) ?? UUID().uuidString.lowercased()
        self.name = try c.decode(String.self, forKey: .name)
        self.protocolKind = try c.decodeIfPresent(ProviderProtocol.self, forKey: .protocolKind) ?? .openai
        self.baseURL = try c.decode(String.self, forKey: .baseURL)
        self.apiKey = try c.decodeIfPresent(String.self, forKey: .apiKey) ?? ""
        self.defaultModel = try c.decodeIfPresent(String.self, forKey: .defaultModel) ?? ""
        self.models = try c.decodeIfPresent([String].self, forKey: .models) ?? []
        self.enabled = try c.decodeIfPresent(Bool.self, forKey: .enabled) ?? true
    }

    public var normalizedBaseURL: String {
        var s = baseURL.trimmingCharacters(in: .whitespacesAndNewlines)
        while s.hasSuffix("/") { s.removeLast() }
        return s
    }

    private var baseComponents: URLComponents? {
        guard let parts = URLComponents(string: normalizedBaseURL),
              ["http", "https"].contains(parts.scheme?.lowercased() ?? ""),
              parts.host?.isEmpty == false, parts.url != nil else { return nil }
        return parts
    }

    public var isValidBaseURL: Bool {
        guard let parts = baseComponents else { return false }
        return parts.user == nil && parts.password == nil && parts.query == nil && parts.fragment == nil
    }

    public var sanitizedDisplayURL: String {
        guard var parts = baseComponents else { return "Invalid URL" }
        parts.user = nil
        parts.password = nil
        parts.query = nil
        parts.fragment = nil
        return parts.string ?? "Invalid URL"
    }

    /// All deduplicated model IDs configured for this provider (`defaultModel` first, followed by `models`).
    public var allConfiguredModels: [String] {
        var out: [String] = []
        var seen = Set<String>()
        for raw in [defaultModel] + models {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            let key = trimmed.lowercased()
            guard !trimmed.isEmpty, !seen.contains(key) else { continue }
            seen.insert(key)
            out.append(trimmed)
        }
        return out
    }

    /// Applies provider-appropriate authentication headers without conflicting header combinations
    /// on official Anthropic / OAuth endpoints while preserving compatibility with third-party relays.
    public func applyAuthHeaders(to req: inout URLRequest, anthropicVersion: String = "2023-06-01") {
        if protocolKind == .anthropic {
            req.setValue(anthropicVersion, forHTTPHeaderField: "anthropic-version")
            if !apiKey.isEmpty {
                if apiKey.hasPrefix("sk-ant-oat") {
                    req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
                } else if normalizedBaseURL.lowercased().contains("api.anthropic.com") {
                    req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
                } else {
                    req.setValue(apiKey, forHTTPHeaderField: "x-api-key")
                    req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
                }
            }
        } else {
            if !apiKey.isEmpty {
                req.setValue("Bearer \(apiKey)", forHTTPHeaderField: "Authorization")
            }
        }
    }

    /// Queries the upstream `/v1/models` endpoint to discover available model IDs (OpenAI / OpenRouter / Ollama / LM Studio / DeepSeek / Anthropic).
    public func fetchAvailableModels(timeout: TimeInterval = 15) async throws -> [String] {
        let base = normalizedBaseURL
        let urlStr = base.hasSuffix("/v1") ? "\(base)/models" : "\(base)/v1/models"
        guard isValidBaseURL, let url = URL(string: urlStr) else { throw URLError(.badURL) }
        var req = URLRequest(url: url, timeoutInterval: timeout)
        req.httpMethod = "GET"
        applyAuthHeaders(to: &req)

        let (data, resp) = try await URLSession.shared.data(for: req)
        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
        guard (200..<300).contains(status) else {
            let msg = String(data: data, encoding: .utf8)?.prefix(200) ?? "HTTP \(status)"
            throw NSError(domain: "OpenAGManager", code: status, userInfo: [NSLocalizedDescriptionKey: "GET /v1/models failed (\(status)): \(msg)"])
        }

        let json = try JSONSerialization.jsonObject(with: data)
        var rawIds: [String] = []
        if let root = json as? [String: Any], let arr = root["data"] as? [[String: Any]] {
            rawIds = arr.compactMap { $0["id"] as? String }
        } else if let root = json as? [String: Any], let arr = root["models"] as? [[String: Any]] {
            rawIds = arr.compactMap { ($0["id"] as? String) ?? ($0["name"] as? String) }
        } else if let arr = json as? [[String: Any]] {
            rawIds = arr.compactMap { $0["id"] as? String }
        }

        var seen = Set<String>()
        var deduped: [String] = []
        for id in rawIds {
            let t = id.trimmingCharacters(in: .whitespacesAndNewlines)
            let k = t.lowercased()
            guard !t.isEmpty, !seen.contains(k) else { continue }
            seen.insert(k)
            deduped.append(t)
        }
        return deduped
    }
}

public struct ModelRouteRule: Codable, Equatable, Identifiable, Sendable {
    public var id: String
    public var pattern: String // prefix match (case-insensitive) or "*" wildcard
    public var targetId: String // "antigravity" or CustomAPIProvider.id
    public var targetModel: String? // optional model rewrite

    public init(
        id: String = UUID().uuidString.lowercased(),
        pattern: String,
        targetId: String,
        targetModel: String? = nil
    ) {
        self.id = id
        self.pattern = pattern
        self.targetId = targetId
        self.targetModel = targetModel
    }

    public func matches(model: String) -> Bool {
        let p = pattern.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard !p.isEmpty else { return false }
        let m = model.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if p == "*" { return true }
        if p.hasSuffix("*") {
            return m.hasPrefix(String(p.dropLast()))
        }
        return m == p || m.hasPrefix(p)
    }
}

public struct CatalogModel: Equatable, Sendable {
    public let id: String
    public let name: String
    public let providerLabel: String
    public let reasoning: Bool
    public let behavesAs: String

    public init(
        id: String,
        name: String,
        providerLabel: String,
        reasoning: Bool = true,
        behavesAs: String = "claude-sonnet-4-6"
    ) {
        self.id = id
        self.name = name
        self.providerLabel = providerLabel
        self.reasoning = reasoning
        self.behavesAs = behavesAs
    }
}

public struct ProxyConfig: Codable, Equatable, Sendable {
    public static let antigravityTargetId = "antigravity"
    public static let codexTargetId = "codex"

    public var port: Int
    public var apiKey: String
    public var requireAuth: Bool
    public var autoStart: Bool
    public var defaultTargetId: String
    public var defaultAntigravityModel: String
    public var defaultCodexModel: String
    public var antigravityEnabled: Bool
    public var codexEnabled: Bool
    public var sessionLoadBalancing: Bool
    public var providers: [CustomAPIProvider]
    public var modelRoutes: [ModelRouteRule]

    public init(
        port: Int = 8317,
        apiKey: String = "sk-openag-local",
        requireAuth: Bool = false,
        autoStart: Bool = false,
        defaultTargetId: String = ProxyConfig.antigravityTargetId,
        defaultAntigravityModel: String = "ag/claude-sonnet-5-5",
        defaultCodexModel: String = "gpt-6.2-sol",
        antigravityEnabled: Bool = true,
        codexEnabled: Bool = true,
        sessionLoadBalancing: Bool = true,
        providers: [CustomAPIProvider] = [],
        modelRoutes: [ModelRouteRule] = []
    ) {
        self.port = max(1024, min(65535, port))
        self.apiKey = apiKey
        self.requireAuth = requireAuth
        self.autoStart = autoStart
        self.defaultTargetId = defaultTargetId
        self.defaultAntigravityModel = Self.normalizeDefaultAntigravityModel(defaultAntigravityModel)
        self.defaultCodexModel = defaultCodexModel
        self.antigravityEnabled = antigravityEnabled
        self.codexEnabled = codexEnabled
        self.sessionLoadBalancing = sessionLoadBalancing
        self.providers = providers
        self.modelRoutes = modelRoutes
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.port = max(1024, min(65535, try c.decodeIfPresent(Int.self, forKey: .port) ?? 8317))
        self.apiKey = try c.decodeIfPresent(String.self, forKey: .apiKey) ?? "sk-openag-local"
        self.requireAuth = try c.decodeIfPresent(Bool.self, forKey: .requireAuth) ?? false
        self.autoStart = try c.decodeIfPresent(Bool.self, forKey: .autoStart) ?? false
        self.defaultTargetId = try c.decodeIfPresent(String.self, forKey: .defaultTargetId) ?? Self.antigravityTargetId
        let rawAG = try c.decodeIfPresent(String.self, forKey: .defaultAntigravityModel) ?? "ag/claude-sonnet-5-5"
        self.defaultAntigravityModel = Self.normalizeDefaultAntigravityModel(rawAG)
        self.defaultCodexModel = try c.decodeIfPresent(String.self, forKey: .defaultCodexModel) ?? "gpt-6.2-sol"
        self.antigravityEnabled = try c.decodeIfPresent(Bool.self, forKey: .antigravityEnabled) ?? true
        self.codexEnabled = try c.decodeIfPresent(Bool.self, forKey: .codexEnabled) ?? true
        self.sessionLoadBalancing = try c.decodeIfPresent(Bool.self, forKey: .sessionLoadBalancing) ?? true
        self.providers = try c.decodeIfPresent([CustomAPIProvider].self, forKey: .providers) ?? []
        self.modelRoutes = try c.decodeIfPresent([ModelRouteRule].self, forKey: .modelRoutes) ?? []
    }

    public var hasValidAuthentication: Bool {
        let key = apiKey.trimmingCharacters(in: .whitespacesAndNewlines)
        return !requireAuth || (!key.isEmpty && key != "sk-openag-local")
    }

    public func validate() throws {
        guard hasValidAuthentication else {
            throw NSError(domain: "OpenAGManager", code: 401, userInfo: [NSLocalizedDescriptionKey: "Proxy authentication requires a nonempty, non-default API key."])
        }
        guard providers.allSatisfy(\.isValidBaseURL) else { throw URLError(.badURL) }
    }

    public static func normalizeDefaultAntigravityModel(_ raw: String) -> String {
        switch raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "claude-sonnet-5-5-high", "claude-sonnet-5-5-medium", "claude-sonnet-5-5-low":
            return "ag/claude-sonnet-5-5"
        case "claude-opus-5-5-high", "claude-opus-5-5-medium", "claude-opus-5-5-low":
            return "ag/claude-opus-5-5"
        case "gemini-4-neon-high", "gemini-4-neon-medium", "gemini-4-neon-low", "gemini-4-neon-xhigh":
            return "gemini-4-neon"
        case "gemini-4-carbon-high", "gemini-4-carbon-medium", "gemini-4-carbon-low":
            return "gemini-4-carbon"
        case "gemini-4-hydrogen-high", "gemini-4-hydrogen-medium", "gemini-4-hydrogen-low", "gemini-4-hydrogen-xhigh":
            return "gemini-4-hydrogen"
        case "gemini-helium-xhigh", "gemini-helium-high", "gemini-helium-medium", "gemini-helium-low",
             "gemini-4-helium", "gemini-4-helium-xhigh", "gemini-4-helium-high", "gemini-4-helium-medium", "gemini-4-helium-low":
            return "gemini-helium"
        default:
            return raw
        }
    }

    public var baseURL: String {
        "http://127.0.0.1:\(port)"
    }

    public func isTargetEnabled(_ targetId: String) -> Bool {
        if targetId == Self.antigravityTargetId { return antigravityEnabled }
        if targetId == Self.codexTargetId { return codexEnabled }
        return providers.contains(where: { $0.id == targetId && $0.enabled })
    }

    public var activeDefaultModel: String {
        if defaultTargetId == Self.codexTargetId && codexEnabled {
            return defaultCodexModel
        }
        if defaultTargetId == Self.antigravityTargetId && antigravityEnabled {
            return defaultAntigravityModel
        }
        if let prov = providers.first(where: { $0.id == defaultTargetId && $0.enabled }),
           !prov.defaultModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return prov.defaultModel.trimmingCharacters(in: .whitespacesAndNewlines)
        }
        if codexEnabled { return defaultCodexModel }
        if antigravityEnabled { return defaultAntigravityModel }
        if let first = providers.first(where: { $0.enabled && !$0.defaultModel.isEmpty }) {
            return first.defaultModel
        }
        return defaultAntigravityModel
    }

    public static let builtInCodexModels: [CatalogModel] = [
        CatalogModel(id: "gpt-6.3-astra", name: "GPT 6.3 Astra", providerLabel: "Codex", reasoning: true, behavesAs: "claude-opus-4-8"),
        CatalogModel(id: "gpt-6.2-sol", name: "GPT 6.2 Sol", providerLabel: "Codex", reasoning: true, behavesAs: "claude-opus-4-8"),
        CatalogModel(id: "gpt-6.2-astra", name: "GPT 6.2 Astra", providerLabel: "Codex", reasoning: true, behavesAs: "claude-opus-4-8"),
        CatalogModel(id: "gpt-6.1-terra", name: "GPT 6.1 Terra", providerLabel: "Codex", reasoning: true, behavesAs: "claude-opus-4-8"),
        CatalogModel(id: "gpt-6.1-sol", name: "GPT 6.1 Sol", providerLabel: "Codex", reasoning: true, behavesAs: "claude-opus-4-8"),
        CatalogModel(id: "gpt-6-astra", name: "GPT 6 Astra", providerLabel: "Codex", reasoning: true, behavesAs: "claude-opus-4-8"),
        CatalogModel(id: "gpt-6-sol", name: "GPT 6 Sol", providerLabel: "Codex", reasoning: true, behavesAs: "claude-opus-4-8"),
        CatalogModel(id: "gpt-6-luna", name: "GPT 6 Luna", providerLabel: "Codex", reasoning: true, behavesAs: "claude-opus-4-8"),
        CatalogModel(id: "gpt-5.6-luna", name: "GPT 5.6 Luna", providerLabel: "Codex", reasoning: true, behavesAs: "claude-opus-4-8")
    ]

    /// Returns the authoritative live/cached Codex model list (deduplicated) when available,
    /// falling back to `builtInCodexModels` only when no live or cached catalog is present.
    public static func mergedCodexModels(discovered: [CatalogModel]) -> [CatalogModel] {
        guard !discovered.isEmpty else { return builtInCodexModels }
        var out: [CatalogModel] = []
        var seen = Set<String>()
        for item in discovered {
            let key = item.id.lowercased()
            guard !key.isEmpty, seen.insert(key).inserted else { continue }
            out.append(item)
        }
        return out.isEmpty ? builtInCodexModels : out
    }

    public func catalogModels(accounts: [ManagedAccount] = [], codexModels: [CatalogModel] = []) -> [CatalogModel] {
        var list: [CatalogModel] = []
        var seenIds = Set<String>()
        var seenAntigravityFamilies = Set<String>()

        func normalizeFamily(_ id: String) -> String {
            var s = id.lowercased()
            if s.hasPrefix("ag/") {
                s = String(s.dropFirst(3))
            } else if s.hasPrefix("antigravity/") {
                s = String(s.dropFirst("antigravity/".count))
            }
            if s.hasSuffix("-disabled") { s.removeLast("-disabled".count) }
            for suffix in ["-xhigh", "-high", "-medium", "-low"] {
                if s.hasSuffix(suffix) {
                    s = String(s.dropLast(suffix.count))
                    break
                }
            }
            if s == "gemini-4-helium" || s == "helium" { return "gemini-helium" }
            return s
        }

        func add(_ item: CatalogModel, trackAGFamily: Bool = false) {
            let key = item.id.lowercased()
            guard !key.isEmpty, !seenIds.contains(key) else { return }
            if trackAGFamily {
                let fam = normalizeFamily(key)
                guard !seenAntigravityFamilies.contains(fam) else { return }
                seenAntigravityFamilies.insert(fam)
            }
            seenIds.insert(key)
            // Catalog insertion order must not override explicit rules or exact provider matches.
            let target = resolveRoute(for: item.id, codexModels: codexModels).targetId
            let label: String
            switch target {
            case Self.antigravityTargetId: label = "Antigravity"
            case Self.codexTargetId: label = "Codex"
            default: label = provider(for: target)?.name ?? item.providerLabel
            }
            list.append(CatalogModel(id: item.id, name: item.name, providerLabel: label,
                                     reasoning: item.reasoning, behavesAs: item.behavesAs))
        }

        if antigravityEnabled {
            // Clean effort-free IDs: Claude Code's effort slider dynamically selects -low/-medium/-high/-xhigh in the proxy.
            // Claude models use the `ag/` prefix so they never collide with direct Anthropic/SKD providers.
            add(CatalogModel(id: "gemini-4-neon", name: "Gemini 4 Neon", providerLabel: "Antigravity", reasoning: true, behavesAs: "claude-opus-4-8"), trackAGFamily: true)
            add(CatalogModel(id: "gemini-4-carbon", name: "Gemini 4 Carbon", providerLabel: "Antigravity", reasoning: true, behavesAs: "claude-sonnet-4-6"), trackAGFamily: true)
            add(CatalogModel(id: "gemini-4-hydrogen", name: "Gemini 4 Hydrogen", providerLabel: "Antigravity", reasoning: true, behavesAs: "claude-opus-4-8"), trackAGFamily: true)
            add(CatalogModel(id: "gemini-helium", name: "Gemini Helium", providerLabel: "Antigravity", reasoning: true, behavesAs: "claude-opus-4-8"), trackAGFamily: true)
            add(CatalogModel(id: "ag/claude-opus-5-5", name: "Claude Opus 5.5", providerLabel: "Antigravity", reasoning: true, behavesAs: "claude-opus-4-6"), trackAGFamily: true)
            add(CatalogModel(id: "ag/claude-sonnet-5-5", name: "Claude Sonnet 5.5", providerLabel: "Antigravity", reasoning: true, behavesAs: "claude-sonnet-4-6"), trackAGFamily: true)
            add(CatalogModel(id: "gemini-3-flash", name: "Gemini 3 Flash", providerLabel: "Antigravity", reasoning: false, behavesAs: "claude-haiku-4-5"), trackAGFamily: true)
        }

        if codexEnabled {
            // All Codex models support low/medium/high/xhigh/max(/ultra/persistent) via Responses API `reasoning.effort`
            for item in Self.mergedCodexModels(discovered: codexModels) {
                add(item)
            }
        }

        for prov in providers where prov.enabled {
            let provLower = "\(prov.name) \(prov.baseURL)".lowercased()
            let isDeepSeek = provLower.contains("deepseek")

            if isDeepSeek {
                add(CatalogModel(id: "deepseek-v4-pro", name: "DeepSeek V4 Pro", providerLabel: prov.name, reasoning: true, behavesAs: "claude-opus-4-8"))
                add(CatalogModel(id: "deepseek-flash", name: "DeepSeek V4.1 Flash", providerLabel: prov.name, reasoning: true, behavesAs: "claude-sonnet-4-6"))
            }

            for m in prov.allConfiguredModels {
                let lower = m.lowercased()
                // Skip legacy DeepSeek aliases when modern V4 models are already registered
                if isDeepSeek && (lower == "deepseek-chat" || lower == "deepseek-reasoner") {
                    continue
                }
                let isReasoning = lower.contains("reasoner") || lower.contains("v4-pro") || lower.contains("opus") || lower.contains("sonnet") || lower.contains("haiku-5-5") || lower.contains("gpt-6") || lower.contains("gpt-5") || lower.contains("gemini-4") || lower.contains("r1") || lower.contains("o3") || lower.contains("o4")
                let behaves: String
                switch lower {
                case "claude-opus-5-5": behaves = "claude-opus-5-5"
                case "claude-sonnet-5-5": behaves = "claude-sonnet-5-5"
                case "claude-haiku-5-5": behaves = "claude-haiku-5-5"
                case "claude-opus-4-8": behaves = "claude-opus-4-8"
                case "claude-opus-4-7": behaves = "claude-opus-4-7"
                case "claude-opus-4-6": behaves = "claude-opus-4-6"
                case "claude-sonnet-4-6": behaves = "claude-sonnet-4-6"
                case "claude-haiku-4-5": behaves = "claude-haiku-4-5"
                default:
                    if lower.contains("opus") || lower.contains("v4-pro") || lower.contains("reasoner") || lower.contains("gpt-6") || lower.contains("gpt-5") || lower.contains("o3") || lower.contains("o4") {
                        behaves = "claude-opus-4-8"
                    } else if lower.contains("haiku") || lower.contains("flash") {
                        behaves = "claude-haiku-4-5"
                    } else {
                        behaves = "claude-sonnet-4-6"
                    }
                }
                let niceName: String
                switch lower {
                case "deepseek-v4-pro": niceName = "DeepSeek V4 Pro"
                case "deepseek-flash": niceName = "DeepSeek V4.1 Flash"
                case "claude-opus-5-5": niceName = "Claude Opus 5.5"
                case "claude-sonnet-5-5": niceName = "Claude Sonnet 5.5"
                case "claude-haiku-5-5": niceName = "Claude Haiku 5.5"
                case "claude-opus-4-8": niceName = "Claude Opus 4.8"
                case "claude-opus-4-7": niceName = "Claude Opus 4.7"
                case "claude-opus-4-6": niceName = "Claude Opus 4.6"
                case "claude-sonnet-4-6": niceName = "Claude Sonnet 4.6"
                default: niceName = m
                }
                add(CatalogModel(id: m, name: niceName, providerLabel: prov.name, reasoning: isReasoning, behavesAs: behaves))
            }
        }

        if antigravityEnabled {
            for acc in accounts {
                for m in acc.quota?.models ?? [] {
                    add(CatalogModel(id: m.name, name: m.label, providerLabel: "Antigravity", reasoning: true, behavesAs: "claude-sonnet-4-6"), trackAGFamily: true)
                }
            }
        }
        return list
    }

    public func resolveRoute(for requestedModel: String, codexModels: [CatalogModel] = []) -> (targetId: String, mappedModel: String) {
        let trimmed = requestedModel.trimmingCharacters(in: .whitespacesAndNewlines)
        let lower = trimmed.lowercased()

        // 1. Explicit user routing rules always take top priority (if target is enabled)
        for rule in modelRoutes where rule.matches(model: trimmed) {
            if isTargetEnabled(rule.targetId) {
                let mapped = (rule.targetModel?.trimmingCharacters(in: .whitespacesAndNewlines)).flatMap { $0.isEmpty ? nil : $0 } ?? trimmed
                return (rule.targetId, mapped)
            }
        }

        // 2. Exact match on an enabled custom provider's configured models (also matching with trailing `[1m]` stripped)
        let baseLower: String = {
            if let bracket = lower.firstIndex(of: "[") {
                return String(lower[..<bracket])
            }
            return lower
        }()
        if !baseLower.isEmpty,
           let matchedProvider = providers.first(where: { prov in
               prov.enabled && prov.allConfiguredModels.contains(where: {
                   let ml = $0.lowercased()
                   return ml == lower || ml == baseLower
               })
           }) {
            return (matchedProvider.id, trimmed)
        }

        // 3. Family auto-routing for DeepSeek custom providers (deepseek-chat, deepseek-reasoner, etc.)
        if lower.hasPrefix("deepseek"),
           let dsProvider = providers.first(where: {
               $0.enabled && ($0.baseURL.lowercased().contains("deepseek") || $0.name.lowercased().contains("deepseek"))
           }) {
            return (dsProvider.id, trimmed)
        }

        // 4. Built-in families (only when enabled)
        if codexEnabled {
            var codexBase = lower
            if codexBase.hasPrefix("codex/") {
                codexBase = String(codexBase.dropFirst("codex/".count))
            }
            if let bracket = codexBase.firstIndex(of: "[") {
                codexBase = String(codexBase[..<bracket])
            }
            if lower.hasPrefix("codex/")
                || codexBase.hasPrefix("gpt-5") || codexBase.hasPrefix("gpt-6") || codexBase.hasPrefix("gpt-7")
                || codexBase.hasPrefix("gpt-reserve") || codexBase.hasPrefix("codex")
                || (!codexBase.isEmpty && codexModels.contains(where: { $0.id.lowercased() == codexBase })) {
                return (Self.codexTargetId, trimmed)
            }
        }
        if antigravityEnabled {
            var agBase = lower
            if agBase.hasPrefix("ag/") {
                agBase = String(agBase.dropFirst(3))
            } else if agBase.hasPrefix("antigravity/") {
                agBase = String(agBase.dropFirst("antigravity/".count))
            }
            if let bracket = agBase.firstIndex(of: "[") {
                agBase = String(agBase[..<bracket])
            }
            let isEffortSuffixed = agBase.hasSuffix("-high") || agBase.hasSuffix("-low") || agBase.hasSuffix("-medium") || agBase.hasSuffix("-xhigh")
            if lower.hasPrefix("ag/") || lower.hasPrefix("antigravity/")
                || agBase.hasPrefix("gemini-")
                || agBase == "helium" || agBase.hasPrefix("helium-")
                || agBase.hasPrefix("gpt-oss-")
                || agBase == "orchestrator" || agBase == "orchestrator-carbon" || agBase == "orchestrator-neon" || agBase == "orchestrator-argon"
                || agBase == "claude-sonnet-5-5" || agBase == "claude-opus-5-5"
                || (agBase.hasPrefix("claude-") && isEffortSuffixed) {
                return (Self.antigravityTargetId, trimmed)
            }
        }

        // 5. Default upstream target (if enabled)
        if isTargetEnabled(defaultTargetId) {
            if defaultTargetId == Self.codexTargetId {
                return (Self.codexTargetId, trimmed.isEmpty ? defaultCodexModel : trimmed)
            }
            if defaultTargetId == Self.antigravityTargetId {
                return (Self.antigravityTargetId, trimmed)
            }
            if let prov = providers.first(where: { $0.id == defaultTargetId && $0.enabled }) {
                return (prov.id, trimmed.isEmpty ? prov.defaultModel : trimmed)
            }
        }

        // 6. Fallback to any enabled upstream
        if antigravityEnabled { return (Self.antigravityTargetId, trimmed) }
        if codexEnabled { return (Self.codexTargetId, trimmed.isEmpty ? defaultCodexModel : trimmed) }
        if let prov = providers.first(where: \.enabled) {
            return (prov.id, trimmed.isEmpty ? prov.defaultModel : trimmed)
        }
        return ("", trimmed)
    }

    public func provider(for id: String) -> CustomAPIProvider? {
        providers.first { $0.id == id && $0.enabled }
    }
}

public struct ProxyRequestLog: Identifiable, Equatable, Sendable {
    public let id: UUID
    public let timestamp: Date
    public let method: String
    public let path: String
    public let requestedModel: String
    public let resolvedModel: String
    public let routeLabel: String
    public let statusCode: Int
    public let durationMs: Int
    public let ttftMs: Int?
    public let inputTokens: Int?
    public let outputTokens: Int?
    public let cacheReadTokens: Int?
    public let cacheWriteTokens: Int?
    public let reasoningTokens: Int?
    public let isStream: Bool?
    public let error: String?

    public init(
        id: UUID = UUID(),
        timestamp: Date = Date(),
        method: String,
        path: String,
        requestedModel: String,
        resolvedModel: String,
        routeLabel: String,
        statusCode: Int,
        durationMs: Int,
        ttftMs: Int? = nil,
        inputTokens: Int? = nil,
        outputTokens: Int? = nil,
        cacheReadTokens: Int? = nil,
        cacheWriteTokens: Int? = nil,
        reasoningTokens: Int? = nil,
        isStream: Bool? = nil,
        error: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.method = method
        self.path = path
        self.requestedModel = requestedModel
        self.resolvedModel = resolvedModel
        self.routeLabel = routeLabel
        self.statusCode = statusCode
        self.durationMs = durationMs
        self.ttftMs = ttftMs
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.reasoningTokens = reasoningTokens
        self.isStream = isStream
        self.error = error
    }
}

// MARK: - Persistence

public final class ProxyConfigStore: Sendable {
    private static let ioLock = NSLock()
    public let fileURL: URL

    public static var defaultFileURL: URL {
        SystemOps.appSupportDirectory.appendingPathComponent("proxy_config.json")
    }

    public init(fileURL: URL = ProxyConfigStore.defaultFileURL) {
        self.fileURL = fileURL
    }

    public func load() -> ProxyConfig {
        // Legacy callers must not auto-start with authentication accidentally disabled.
        (try? loadChecked()) ?? ProxyConfig(apiKey: "", requireAuth: true, antigravityEnabled: false, codexEnabled: false)
    }

    public func loadChecked() throws -> ProxyConfig {
        try Self.ioLock.withLock {
            var info = stat()
            guard lstat(fileURL.path, &info) == 0 else {
                if errno == ENOENT { return ProxyConfig() }
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
            guard info.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EINVAL) }
            let config = try JSONDecoder().decode(ProxyConfig.self, from: Data(contentsOf: fileURL))
            try config.validate()
            return config
        }
    }

    public func save(_ config: ProxyConfig) throws {
        try config.validate()
        Self.ioLock.lock()
        defer { Self.ioLock.unlock() }
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(config)
        try SystemOps.atomicReplace(path: fileURL.path, data: data, mode: 0o600)
    }
}

// MARK: - Client Configuration Helpers (Claude Code / OpenCode / Pi)

public enum ClientConfigHelper {
    private static let managedClaudeEnvKeys: [String] = [
        "ANTHROPIC_BASE_URL",
        "ANTHROPIC_API_KEY",
        "ANTHROPIC_AUTH_TOKEN",
        "ANTHROPIC_MODEL",
        "ANTHROPIC_DEFAULT_OPUS_MODEL",
        "ANTHROPIC_DEFAULT_SONNET_MODEL",
        "ANTHROPIC_DEFAULT_HAIKU_MODEL",
        "ANTHROPIC_SMALL_FAST_MODEL",
        "CLAUDE_CODE_OAUTH_TOKEN",
        "CLAUDE_CODE_AUTO_COMPACT_WINDOW",
        "CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC",
        "CLAUDE_CODE_DISABLE_NONSTREAMING_FALLBACK"
    ]

    public static func isClaudeCodeConfiguredForProxy(
        port: Int,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Bool {
        let path = homeDirectory.appendingPathComponent(".claude/settings.json")
        guard let data = try? Data(contentsOf: path),
              let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let env = obj["env"] as? [String: Any],
              let base = env["ANTHROPIC_BASE_URL"] as? String else {
            return false
        }
        let cleaned = base.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return cleaned == "http://127.0.0.1:\(port)"
    }

    public static func applyToClaudeCode(
        baseURL: String,
        apiKey: String,
        model: String,
        models: [CatalogModel] = [],
        preserveExistingModel: Bool = false,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws {
        let claudeDir = homeDirectory.appendingPathComponent(".claude", isDirectory: true)
        try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
        let settingsURL = claudeDir.appendingPathComponent("settings.json")

        let switchEnvURL = claudeDir.appendingPathComponent("provider-switch/env.sh")
        let locks = try claudeLocks(settingsURL, switchEnvURL)
        defer { withExtendedLifetime(locks) {} }
        let settings = try existingConfig(settingsURL)
        let editScript = FileManager.default.fileExists(atPath: switchEnvURL.path)
        if editScript { try backupScript(switchEnvURL) }
        try saveBackup(settings?.0, for: settingsURL)
        var root = settings?.1 ?? [:]

        var env = (root["env"] as? [String: Any]) ?? [:]
        for k in managedClaudeEnvKeys {
            env.removeValue(forKey: k)
        }
        let cleanBase = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let effectiveKey = apiKey.isEmpty ? "sk-openag-local" : apiKey
        var effectiveModel = model.isEmpty ? "claude-sonnet-5-5-high" : model
        if preserveExistingModel,
           let existingModel = (root["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !existingModel.isEmpty,
           (models.isEmpty || models.contains(where: { $0.id.lowercased() == existingModel.lowercased() })) {
            effectiveModel = existingModel
        }

        env["ANTHROPIC_BASE_URL"] = cleanBase
        env["ANTHROPIC_API_KEY"] = effectiveKey
        env["ANTHROPIC_MODEL"] = effectiveModel
        env["CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"] = "1"
        root["env"] = env
        root["model"] = effectiveModel

        // Populate Claude Code's native /model picker so every enabled proxy model is switchable mid-chat
        if !models.isEmpty {
            let pickerOptions: [[String: Any]] = models.map { item in
                [
                    "model": item.id,
                    "label": "\(item.name) · \(item.providerLabel)",
                    "description": item.id,
                    "behavesAs": item.behavesAs
                ]
            }
            root["modelPicker"] = [
                "replaceBuiltInOptions": true,
                "options": pickerOptions
            ]
        } else {
            root.removeValue(forKey: "modelPicker")
        }

        try writeJSONAtomic(root, to: settingsURL)

        // Sync ~/.claude/provider-switch/env.sh if user has Claude Switch sourced from .zshrc
        if editScript {
            let lines = [
                "# Managed by Open AGManager Proxy",
                "unset " + managedClaudeEnvKeys.joined(separator: " "),
                "export ANTHROPIC_BASE_URL=\(shellQuote(cleanBase))",
                "export ANTHROPIC_API_KEY=\(shellQuote(effectiveKey))",
                "export ANTHROPIC_MODEL=\(shellQuote(effectiveModel))",
                "export CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC='1'"
            ]
            try withRollback(of: settingsURL, snapshot: settings?.0) {
                try writeDataAtomic(Data((lines.joined(separator: "\n") + "\n").utf8), to: switchEnvURL)
            }
        }
    }

    public static func resetClaudeCodeToPro(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws {
        let claudeDir = homeDirectory.appendingPathComponent(".claude", isDirectory: true)
        let settingsURL = claudeDir.appendingPathComponent("settings.json")
        let switchEnvURL = claudeDir.appendingPathComponent("provider-switch/env.sh")
        let locks = try claudeLocks(settingsURL, switchEnvURL)
        defer { withExtendedLifetime(locks) {} }
        let settings = try existingConfig(settingsURL)
        let script = try scriptBackup(for: switchEnvURL)
        let backup = try backupConfig(for: settingsURL)
        if var root = settings?.1 {
            var env = root["env"] as? [String: Any] ?? [:]
            let original = backup["env"] as? [String: Any]
            for key in managedClaudeEnvKeys { env[key] = original?[key] }
            root["env"] = env.isEmpty && original == nil ? nil : env
            root["model"] = backup["model"]
            root["modelPicker"] = backup["modelPicker"]
            try writeJSONAtomic(root, to: settingsURL)
        }

        if let script {
            try withRollback(of: settingsURL, snapshot: settings?.0) {
                try SystemOps.atomicReplace(path: switchEnvURL.path, data: script.bytes, mode: script.mode)
            }
            try retireBackup(for: switchEnvURL)
        }
        try retireBackup(for: settingsURL)
    }

    // MARK: - OpenCode (~/.config/opencode/opencode.json)

    public static func isOpenCodeConfiguredForProxy(
        port: Int,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Bool {
        let path = homeDirectory.appendingPathComponent(".config/opencode/opencode.json")
        guard let data = try? Data(contentsOf: path),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let providers = root["provider"] as? [String: Any],
              let openag = providers["openag"] as? [String: Any],
              let opts = openag["options"] as? [String: Any],
              let base = opts["baseURL"] as? String else {
            return false
        }
        let cleaned = base.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return cleaned == "http://127.0.0.1:\(port)/v1"
    }

    public static func applyToOpenCode(
        baseURL: String,
        apiKey: String,
        defaultModel: String,
        models: [CatalogModel],
        preserveExistingModel: Bool = false,
        preserveExternalDefault: Bool? = nil,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws {
        let dir = homeDirectory.appendingPathComponent(".config/opencode", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let configURL = dir.appendingPathComponent("opencode.json")

        let lock = try clientConfigLock(for: configURL)
        defer { withExtendedLifetime(lock) {} }
        let config = try existingConfig(configURL)
        try saveBackup(config?.0, for: configURL)
        var root = config?.1 ?? ["$schema": "https://opencode.ai/config.json"]

        let cleanBase = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let effectiveKey = apiKey.isEmpty ? "sk-openag-local" : apiKey
        var effectiveModel = defaultModel.isEmpty ? "claude-sonnet-5-5-high" : defaultModel
        if preserveExistingModel,
           let existingFull = (root["model"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           existingFull.hasPrefix("openag/") {
            let existingId = String(existingFull.dropFirst("openag/".count))
            if !existingId.isEmpty,
               (models.isEmpty || models.contains(where: { $0.id.lowercased() == existingId.lowercased() })) {
                effectiveModel = existingId
            }
        }

        var modelsDict: [String: Any] = [:]
        for item in models {
            modelsDict[item.id] = Self.openCodeModelMetadata(id: item.id, name: "\(item.name) · \(item.providerLabel)", reasoning: item.reasoning)
        }
        if modelsDict[effectiveModel] == nil {
            modelsDict[effectiveModel] = Self.openCodeModelMetadata(id: effectiveModel, name: effectiveModel, reasoning: true)
        }

        var providers = (root["provider"] as? [String: Any]) ?? [:]
        providers["openag"] = [
            "npm": "@ai-sdk/openai-compatible",
            "name": "Open AGManager Proxy",
            "options": [
                "baseURL": "\(cleanBase)/v1",
                "apiKey": effectiveKey
            ],
            "models": modelsDict
        ]
        root["provider"] = providers
        if preserveExternalDefault ?? preserveExistingModel, (root["model"] as? String)?.hasPrefix("openag/") != true {
            try writeJSONAtomic(root, to: configURL)
            return
        }
        if var existingEnabled = root["enabled_providers"] as? [String] {
            if !existingEnabled.contains("openag") {
                existingEnabled.append("openag")
            }
            root["enabled_providers"] = existingEnabled
        } else {
            root["enabled_providers"] = ["openag"]
        }
        root["model"] = "openag/\(effectiveModel)"

        try writeJSONAtomic(root, to: configURL)
    }

    public static func resetOpenCode(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws {
        let configURL = homeDirectory.appendingPathComponent(".config/opencode/opencode.json")
        let lock = try clientConfigLock(for: configURL)
        defer { withExtendedLifetime(lock) {} }
        let backup = try backupConfig(for: configURL)
        guard var root = try existingConfig(configURL)?.1 else { return try retireBackup(for: configURL) }
        if var providers = root["provider"] as? [String: Any] {
            providers["openag"] = (backup["provider"] as? [String: Any])?["openag"]
            if providers.isEmpty {
                root.removeValue(forKey: "provider")
            } else {
                root["provider"] = providers
            }
        }
        if let enabled = root["enabled_providers"] as? [String],
           (backup["enabled_providers"] as? [String])?.contains("openag") != true {
            let remaining = enabled.filter { $0 != "openag" }
            root["enabled_providers"] = remaining.isEmpty ? backup["enabled_providers"] : remaining
        }
        if let model = root["model"] as? String, model.hasPrefix("openag/") {
            root["model"] = backup["model"]
        }
        try writeJSONAtomic(root, to: configURL)
        try retireBackup(for: configURL)
    }

    // MARK: - Pi (~/.pi/agent/models.json + ~/.pi/agent/settings.json)

    public static func isPiConfiguredForProxy(
        port: Int,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> Bool {
        let modelsURL = homeDirectory.appendingPathComponent(".pi/agent/models.json")
        guard let data = try? Data(contentsOf: modelsURL),
              let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let providers = root["providers"] as? [String: Any],
              let openag = providers["openag"] as? [String: Any],
              let base = openag["baseUrl"] as? String else {
            return false
        }
        let cleaned = base.trimmingCharacters(in: .whitespacesAndNewlines).trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        return cleaned == "http://127.0.0.1:\(port)"
    }

    public static func applyToPi(
        baseURL: String,
        apiKey: String,
        defaultModel: String,
        models: [CatalogModel],
        preserveExistingModel: Bool = false,
        preserveExternalDefault: Bool? = nil,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws {
        let dir = homeDirectory.appendingPathComponent(".pi/agent", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let cleanBase = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let effectiveKey = apiKey.isEmpty ? "sk-openag-local" : apiKey
        var effectiveModel = defaultModel.isEmpty ? "claude-sonnet-5-5-high" : defaultModel

        let modelsURL = dir.appendingPathComponent("models.json")
        let settingsURL = dir.appendingPathComponent("settings.json")
        let locks = try [clientConfigLock(for: modelsURL), clientConfigLock(for: settingsURL)]
        defer { withExtendedLifetime(locks) {} }
        let previousModels = try existingConfig(modelsURL)
        let settings = try existingConfig(settingsURL)
        try saveBackup(previousModels?.0, for: modelsURL)
        try saveBackup(settings?.0, for: settingsURL)
        var settingsRoot = settings?.1 ?? [:]
        if preserveExistingModel,
           (settingsRoot["defaultProvider"] as? String) == "openag",
           let existingModel = (settingsRoot["defaultModel"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines),
           !existingModel.isEmpty,
           (models.isEmpty || models.contains(where: { $0.id.lowercased() == existingModel.lowercased() })) {
            effectiveModel = existingModel
        }

        // 1. Update ~/.pi/agent/models.json
        var modelsRoot = previousModels?.1 ?? [:]

        // Pi uses this budget for compaction, not as a wire parameter. Larger Codex
        // windows also replay more cached input per turn; keep the conservative default.
        var piModels: [[String: Any]] = []
        var seen = Set<String>()
        for item in models {
            seen.insert(item.id.lowercased())
            piModels.append(Self.piModelEntry(
                id: item.id,
                name: "\(item.name) · \(item.providerLabel)",
                reasoning: item.reasoning
            ))
        }
        if !seen.contains(effectiveModel.lowercased()) {
            piModels.insert(Self.piModelEntry(
                id: effectiveModel,
                name: effectiveModel,
                reasoning: true
            ), at: 0)
        }

        var providers = (modelsRoot["providers"] as? [String: Any]) ?? [:]
        providers["openag"] = [
            "name": "Open AGManager Proxy",
            "baseUrl": cleanBase,
            "apiKey": effectiveKey,
            "api": "anthropic-messages",
            "models": piModels
        ]
        modelsRoot["providers"] = providers
        try writeJSONAtomic(modelsRoot, to: modelsURL)

        if preserveExternalDefault ?? preserveExistingModel, settingsRoot["defaultProvider"] as? String != "openag" { return }

        // 2. Update ~/.pi/agent/settings.json defaultProvider / defaultModel / enabledModels (merging existing entries)
        settingsRoot["defaultProvider"] = "openag"
        settingsRoot["defaultModel"] = effectiveModel
        if var existingEnabled = settingsRoot["enabledModels"] as? [String] {
            if !existingEnabled.contains("openag/*") {
                existingEnabled.append("openag/*")
            }
            settingsRoot["enabledModels"] = existingEnabled
        } else {
            settingsRoot["enabledModels"] = ["openag/*"]
        }
        try withRollback(of: modelsURL, snapshot: previousModels?.0) {
            try writeJSONAtomic(settingsRoot, to: settingsURL)
        }
    }

    public static func resetPi(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws {
        let dir = homeDirectory.appendingPathComponent(".pi/agent", isDirectory: true)
        let modelsURL = dir.appendingPathComponent("models.json")
        let settingsURL = dir.appendingPathComponent("settings.json")
        let locks = try [clientConfigLock(for: modelsURL), clientConfigLock(for: settingsURL)]
        defer { withExtendedLifetime(locks) {} }
        let models = try existingConfig(modelsURL)
        let settings = try existingConfig(settingsURL)
        let modelBackup = try backupConfig(for: modelsURL)
        let settingsBackup = try backupConfig(for: settingsURL)
        var changedModels = false
        if var root = models?.1, var providers = root["providers"] as? [String: Any], providers["openag"] != nil {
            let backup = modelBackup
            providers["openag"] = (backup["providers"] as? [String: Any])?["openag"]
            changedModels = true
            if providers.isEmpty && root.count == 1 && backup.isEmpty {
                try FileManager.default.removeItem(at: modelsURL)
            } else {
                root["providers"] = providers
                try writeJSONAtomic(root, to: modelsURL)
            }
        }

        if var root = settings?.1 {
            let backup = settingsBackup
            if (root["defaultProvider"] as? String) == "openag" {
                root["defaultProvider"] = backup["defaultProvider"]
                root["defaultModel"] = backup["defaultModel"]
            }
            if let enabled = root["enabledModels"] as? [String] {
                let original = backup["enabledModels"] as? [String] ?? []
                let remaining = enabled.filter { !$0.hasPrefix("openag/") || original.contains($0) }
                root["enabledModels"] = remaining.isEmpty ? backup["enabledModels"] : remaining
            }
            try withRollback(of: modelsURL, snapshot: models?.0, changed: changedModels) {
                try writeJSONAtomic(root, to: settingsURL)
            }
        }
        try retireBackup(for: modelsURL)
        try retireBackup(for: settingsURL)
    }

    public static func openCodeConfigSnippet(baseURL: String, apiKey: String, defaultModel: String) -> String {
        let cleanBase = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let key = apiKey.isEmpty ? "sk-openag-local" : apiKey
        let payload: [String: Any] = [
            "$schema": "https://opencode.ai/config.json",
            "provider": [
                "openag": [
                    "npm": "@ai-sdk/openai-compatible",
                    "name": "Open AGManager Proxy",
                    "options": [
                        "baseURL": "\(cleanBase)/v1",
                        "apiKey": key
                    ],
                    "models": [
                        "ag/claude-opus-5-5": ["name": "Claude Opus 5.5"],
                        "ag/claude-sonnet-5-5": ["name": "Claude Sonnet 5.5"],
                        "gemini-4-neon": ["name": "Gemini 4 Neon"],
                        "gemini-4-carbon": ["name": "Gemini 4 Carbon"],
                        "gemini-4-hydrogen": ["name": "Gemini 4 Hydrogen"]
                    ]
                ]
            ],
            "model": "openag/\(defaultModel)"
        ]
        if let data = try? JSONSerialization.data(withJSONObject: payload, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes]),
           let str = String(data: data, encoding: .utf8) {
            return str
        }
        return "{}"
    }

    public static func piEnvSnippet(baseURL: String, apiKey: String, defaultModel: String) -> String {
        let cleanBase = baseURL.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let key = apiKey.isEmpty ? "sk-openag-local" : apiKey
        let safeModel = defaultModel.replacingOccurrences(of: "\r", with: "").replacingOccurrences(of: "\n", with: " ")
        return """
        export ANTHROPIC_BASE_URL=\(shellQuote(cleanBase))
        export ANTHROPIC_API_KEY=\(shellQuote(key))
        export OPENAI_BASE_URL=\(shellQuote("\(cleanBase)/v1"))
        export OPENAI_API_KEY=\(shellQuote(key))
        # Model: \(safeModel)
        """
    }

    private static func shellQuote(_ value: String) -> String {
        "'" + value.replacingOccurrences(of: "'", with: "'\\''") + "'"
    }

    private static func modelHas1MContext(_ idLower: String) -> Bool {
        idLower.contains("gemini-4")
            || idLower.contains("gemini-helium")
            || idLower == "helium"
            || idLower.hasPrefix("helium-")
            || idLower == "deepseek-v4-pro"
            || idLower == "deepseek-flash"
    }

    private static func modelSupportsImage(_ idLower: String) -> Bool {
        idLower != "deepseek-v4-pro"
    }

    private static func modelSupportsXHigh(_ idLower: String) -> Bool {
        idLower.contains("neon") || idLower.contains("hydrogen") || idLower.contains("helium")
            || idLower.contains("gpt-6") || idLower.contains("gpt-5.6")
    }

    private static func piModelEntry(id: String, name: String, reasoning: Bool) -> [String: Any] {
        let idLower = id.lowercased()
        var entry: [String: Any] = [
            "id": id,
            "name": name,
            "reasoning": reasoning,
            "input": modelSupportsImage(idLower) ? ["text", "image"] : ["text"],
            "contextWindow": modelHas1MContext(idLower) ? 1_000_000 : 200_000,
            "maxTokens": 32_768
        ]
        if reasoning {
            // Pi defaults non-built-in anthropic-messages models to budget_tokens (collapsing high & xhigh to 16384).
            // Force adaptive thinking + explicit thinkingLevelMap so output_config.effort passes through faithfully.
            entry["compat"] = ["forceAdaptiveThinking": true]
            entry["thinkingLevelMap"] = [
                "low": "low",
                "medium": "medium",
                "high": "high",
                "xhigh": modelSupportsXHigh(idLower) ? "xhigh" : "high"
            ]
        }
        return entry
    }

    private static func openCodeModelMetadata(id: String, name: String, reasoning: Bool) -> [String: Any] {
        let lower = id.lowercased()
        let has1M = modelHas1MContext(lower)
        let supportsImage = modelSupportsImage(lower)
        var meta: [String: Any] = [
            "name": name,
            "reasoning": reasoning,
            "limit": [
                "context": has1M ? 1_000_000 : 200_000,
                "output": 32_768
            ],
            "modalities": [
                "input": supportsImage ? ["text", "image"] : ["text"],
                "output": ["text"]
            ]
        ]
        if reasoning {
            // @ai-sdk/openai-compatible expects camelCase `reasoningEffort` in OpenCode variants;
            // snake_case `reasoning_effort` is silently dropped for non-default variants like `xhigh`.
            var variants: [String: Any] = [
                "low": ["reasoningEffort": "low"],
                "medium": ["reasoningEffort": "medium"],
                "high": ["reasoningEffort": "high"]
            ]
            if modelSupportsXHigh(lower) {
                variants["xhigh"] = ["reasoningEffort": "xhigh"]
            }
            meta["variants"] = variants
        }
        return meta
    }

    /// Uses an OpenAG-namespaced lock sibling (`<file>.openag.lock`) instead of `<file>.lock`
    /// so external tools like Pi (`proper-lockfile`, which creates `<file>.lock` as a directory) never collide.
    private static func clientConfigLock(for url: URL) throws -> StoreLock {
        try StoreLock(url.appendingPathExtension("openag"))
    }

    private static func claudeLocks(_ settings: URL, _ switchEnv: URL) throws -> [StoreLock] {
        var locks = [try clientConfigLock(for: settings)]
        if FileManager.default.fileExists(atPath: switchEnv.path) {
            locks.append(try clientConfigLock(for: switchEnv))
        }
        return locks
    }

    private static func backupURL(for url: URL) -> URL {
        url.deletingPathExtension().appendingPathExtension("openag.bak")
    }

    private static func saveBackup(_ data: Data?, for url: URL) throws {
        let backup = backupURL(for: url)
        guard try existingConfig(backup) == nil else { return }
        // Record an absent config too, so a second apply never backs up our own proxy values.
        try writeDataAtomic(data ?? Data("{}".utf8), to: backup)
    }

    private static func backupConfig(for url: URL) throws -> [String: Any] {
        try existingConfig(backupURL(for: url))?.1 ?? [:]
    }

    private static func retireBackup(for url: URL) throws {
        do { try FileManager.default.removeItem(at: backupURL(for: url)) }
        catch CocoaError.fileNoSuchFile { return }
    }

    private struct ScriptBackup: Codable {
        let bytes: Data
        let mode: mode_t
    }

    private static func scriptBackup(for url: URL) throws -> ScriptBackup? {
        guard let data = try existingFile(backupURL(for: url)) else { return nil }
        let snapshot = try JSONDecoder().decode(ScriptBackup.self, from: data)
        guard snapshot.mode <= 0o7777 else { throw CocoaError(.fileReadCorruptFile) }
        return snapshot
    }

    private static func backupScript(_ url: URL) throws {
        guard try scriptBackup(for: url) == nil else { return }
        var info = stat()
        guard lstat(url.path, &info) == 0, info.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EINVAL) }
        let original = try ScriptBackup(bytes: Data(contentsOf: url), mode: info.st_mode & 0o7777)
        try writeDataAtomic(JSONEncoder().encode(original), to: backupURL(for: url))
    }

    private static func withRollback(of url: URL, snapshot: Data?, changed: Bool = true, _ writeSecond: () throws -> Void) throws {
        do {
            try writeSecond()
        } catch {
            if changed, let snapshot {
                try writeDataAtomic(snapshot, to: url)
            } else if changed && FileManager.default.fileExists(atPath: url.path) {
                try FileManager.default.removeItem(at: url)
            }
            throw error
        }
    }

    private static func existingFile(_ url: URL) throws -> Data? {
        var info = stat()
        guard lstat(url.path, &info) == 0 else {
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EINVAL) }
        return try Data(contentsOf: url)
    }

    private static func existingConfig(_ url: URL) throws -> (Data, [String: Any])? {
        guard let data = try existingFile(url) else { return nil }
        guard let root = try JSONSerialization.jsonObject(with: data) as? [String: Any] else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return (data, root)
    }

    private static func writeJSONAtomic(_ obj: [String: Any], to url: URL) throws {
        let data = try JSONSerialization.data(withJSONObject: obj, options: [.prettyPrinted, .sortedKeys, .withoutEscapingSlashes])
        var out = data
        out.append(0x0A)
        try writeDataAtomic(out, to: url)
    }

    private static func writeDataAtomic(_ data: Data, to url: URL) throws {
        try SystemOps.atomicReplace(path: url.path, data: data, mode: 0o600)
    }
}
