import Foundation

// MARK: - Codex OAuth Storage & Token Refresh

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
}

public enum CodexError: LocalizedError, Sendable {
    case notAuthenticated
    case refreshFailed(String)
    case httpError(status: Int, message: String)

    public var errorDescription: String? {
        switch self {
        case .notAuthenticated:
            return "Codex OAuth token not found (~/.codex/auth.json or ~/.config/claude-code-proxy/codex/auth.json)"
        case .refreshFailed(let msg):
            return "Codex token refresh failed: \(msg)"
        case .httpError(let status, let msg):
            return "Codex HTTP \(status): \(msg)"
        }
    }
}

public final class CodexAuthStore: @unchecked Sendable {
    public static let clientID = "app_EMoamEEZ73f0CkXaXp7hrann"
    public static let tokenEndpoint = URL(string: "https://auth.openai.com/oauth/token")!
    public static let responsesEndpoint = URL(string: "https://chatgpt.com/backend-api/codex/responses")!
    public static let modelsEndpoint = URL(string: "https://chatgpt.com/backend-api/codex/models?client_version=0.177.3")!

    private let lock = NSLock()
    private var inFlightRefreshTask: Task<CodexAuthData, Error>?
    public let fileURL: URL
    public let modelsFileURL: URL
    private let homeDirectory: URL

    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 60
        return URLSession(configuration: cfg)
    }()

    public static var defaultFileURL: URL {
        SystemOps.appSupportDirectory.appendingPathComponent("codex_auth.json")
    }

    public static var defaultModelsFileURL: URL {
        SystemOps.appSupportDirectory.appendingPathComponent("codex_models.json")
    }

    public init(
        fileURL: URL = CodexAuthStore.defaultFileURL,
        modelsFileURL: URL? = nil,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) {
        self.fileURL = fileURL
        if let modelsFileURL {
            self.modelsFileURL = modelsFileURL
        } else {
            self.modelsFileURL = fileURL.deletingLastPathComponent().appendingPathComponent("codex_models.json")
        }
        self.homeDirectory = homeDirectory
    }

    public func loadBestAvailable() -> CodexAuthData? {
        lock.lock()
        defer { lock.unlock() }

        let existingOwn = readOwnFileLocked()
        var candidates: [CodexAuthData] = []
        if let own = existingOwn {
            candidates.append(own)
        }
        if let ccp = Self.parseCCPAuthFile(homeDirectory.appendingPathComponent(".config/claude-code-proxy/codex/auth.json")) {
            candidates.append(ccp)
        }
        if let cli = Self.parseCodexCLIAuthFile(homeDirectory.appendingPathComponent(".codex/auth.json")) {
            candidates.append(cli)
        }
        guard var best = candidates.max(by: { a, b in
            if a.expiresAt != b.expiresAt { return a.expiresAt < b.expiresAt }
            return a.refreshToken.isEmpty && !b.refreshToken.isEmpty
        }) else {
            return nil
        }
        // Never overwrite a valid saved refreshToken with an empty one from an external source
        if best.refreshToken.isEmpty,
           let fallbackRefresh = candidates.first(where: { !$0.refreshToken.isEmpty })?.refreshToken {
            best.refreshToken = fallbackRefresh
        }
        // Persist best candidate into our own store if ours was missing or older
        if (existingOwn?.expiresAt ?? -1) < best.expiresAt || (existingOwn?.refreshToken.isEmpty == true && !best.refreshToken.isEmpty) {
            try? saveLocked(best)
        }
        return best
    }

    public func importFromExternalSources() -> CodexAuthData? {
        lock.lock()
        defer { lock.unlock() }

        var candidates: [CodexAuthData] = []
        if let ccp = Self.parseCCPAuthFile(homeDirectory.appendingPathComponent(".config/claude-code-proxy/codex/auth.json")) {
            candidates.append(ccp)
        }
        if let cli = Self.parseCodexCLIAuthFile(homeDirectory.appendingPathComponent(".codex/auth.json")) {
            candidates.append(cli)
        }
        guard let best = candidates.max(by: { $0.expiresAt < $1.expiresAt }) else {
            return nil
        }
        try? saveLocked(best)
        return best
    }

    public func save(_ auth: CodexAuthData) throws {
        lock.lock()
        defer { lock.unlock() }
        try saveLocked(auth)
    }

    /// Ensures a fresh Codex OAuth access token using single-flight refresh coalescing so concurrent requests
    /// never race on OpenAI's single-use rotating refresh tokens.
    public func ensureFreshAuth(forceRefresh: Bool = false) async throws -> CodexAuthData {
        if let existingTask = lock.withLock({ inFlightRefreshTask }) {
            return try await existingTask.value
        }

        guard let current = loadBestAvailable() else {
            throw CodexError.notAuthenticated
        }
        if !forceRefresh && !current.isExpiredOrExpiringSoon {
            return current
        }
        guard !current.refreshToken.isEmpty else {
            throw CodexError.refreshFailed("Missing refresh_token")
        }

        enum Resolution {
            case immediate(CodexAuthData)
            case task(Task<CodexAuthData, Error>)
        }

        let resolution: Resolution = lock.withLock {
            if let existingTask = inFlightRefreshTask {
                return .task(existingTask)
            }
            let latest = readOwnFileLocked() ?? current
            if !forceRefresh && !latest.isExpiredOrExpiringSoon {
                return .immediate(latest)
            }
            let seed = latest.refreshToken.isEmpty ? current : latest
            let newTask = Task<CodexAuthData, Error> {
                defer {
                    self.clearInFlightRefreshTask()
                }
                let refreshed = try await Self.refreshOAuthToken(seed)
                try self.save(refreshed)
                return refreshed
            }
            inFlightRefreshTask = newTask
            return .task(newTask)
        }

        switch resolution {
        case .immediate(let auth):
            return auth
        case .task(let taskToAwait):
            return try await taskToAwait.value
        }
    }

    private func clearInFlightRefreshTask() {
        lock.withLock {
            inFlightRefreshTask = nil
        }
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
        let expiresIn = (obj["expires_in"] as? NSNumber)?.int64Value ?? 3600
        let jwtMeta = decodeJWTMetadata(access)
        let expiresAt = jwtMeta.exp ?? (Int64(Date().timeIntervalSince1970) + expiresIn)
        return CodexAuthData(
            accessToken: access,
            refreshToken: newRefresh,
            expiresAt: expiresAt,
            accountId: jwtMeta.accountId ?? current.accountId,
            email: jwtMeta.email ?? current.email
        )
    }

    // MARK: - File Parsers (unit-tested)

    public static func parseCCPAuthFile(_ url: URL) -> CodexAuthData? {
        guard let data = try? Data(contentsOf: url) else { return nil }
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
        guard let data = try? Data(contentsOf: url) else { return nil }
        return parseCodexCLIAuthData(data)
    }

    public static func parseCodexCLIAuthData(_ data: Data) -> CodexAuthData? {
        guard let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tokens = obj["tokens"] as? [String: Any],
              let access = tokens["access_token"] as? String, !access.isEmpty else {
            return nil
        }
        let refresh = (tokens["refresh_token"] as? String) ?? ""
        let jwt = decodeJWTMetadata(access)
        return CodexAuthData(
            accessToken: access,
            refreshToken: refresh,
            expiresAt: jwt.exp ?? 0,
            accountId: (tokens["account_id"] as? String) ?? jwt.accountId,
            email: jwt.email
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

    private func readOwnFileLocked() -> CodexAuthData? {
        guard let data = try? Data(contentsOf: fileURL),
              let auth = try? JSONDecoder().decode(CodexAuthData.self, from: data),
              !auth.accessToken.isEmpty else {
            return nil
        }
        return auth
    }

    private func saveLocked(_ auth: CodexAuthData) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(auth)
        try SystemOps.atomicReplace(path: fileURL.path, data: data, mode: 0o600)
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

    /// Queries `chatgpt.com/backend-api/codex/models` using the active Codex OAuth token and persists the response.
    public func fetchAvailableModels() async throws -> [CatalogModel] {
        var auth = try await ensureFreshAuth()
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
                auth = try await ensureFreshAuth(forceRefresh: true)
                continue
            }
            guard (200..<300).contains(status) else {
                let msg = String(data: data, encoding: .utf8) ?? "HTTP \(status)"
                throw CodexError.httpError(status: status, message: String(msg.prefix(200)))
            }
            let parsed = Self.parseCodexModelsJSON(data)
            if !parsed.isEmpty {
                try? SystemOps.atomicReplace(path: modelsFileURL.path, data: data, mode: 0o600)
            }
            return parsed
        }
        return []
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

    public static func anthropicToCodexResponses(_ body: [String: Any], resolvedModel: String) -> [String: Any] {
        var systemParts: [String] = []
        if let sysStr = body["system"] as? String {
            let trimmed = sysStr.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { systemParts.append(trimmed) }
        } else if let sysBlocks = body["system"] as? [[String: Any]] {
            let joined = sysBlocks.compactMap { $0["text"] as? String }.joined(separator: "\n\n")
            if !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                systemParts.append(joined)
            }
        }

        var inputItems: [[String: Any]] = []
        let rawMessages = (body["messages"] as? [[String: Any]]) ?? []
        for msg in rawMessages {
            let rawRole = ((msg["role"] as? String) ?? "user").lowercased()
            // ChatGPT Codex Responses API strictly rejects `role: "system"` / `"developer"` in `input`
            // (returns HTTP 400 `{"detail":"System messages are not allowed"}`). Lift any in-band
            // system/developer messages (e.g. Claude Code SessionStart hook context) into `instructions`.
            if rawRole == "system" || rawRole == "developer" {
                if let text = msg["content"] as? String {
                    let trimmed = text.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !trimmed.isEmpty { systemParts.append(trimmed) }
                } else if let blocks = msg["content"] as? [[String: Any]] {
                    let joined = blocks.compactMap { $0["text"] as? String }.joined(separator: "\n\n")
                    if !joined.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        systemParts.append(joined)
                    }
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
                    let id = (b["id"] as? String) ?? "call_\(UUID().uuidString.prefix(12))"
                    let name = (b["name"] as? String) ?? "tool"
                    let inputObj = (b["input"] as? [String: Any]) ?? [:]
                    let argsData = (try? JSONSerialization.data(withJSONObject: inputObj)) ?? Data("{}".utf8)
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
                    if let s = b["content"] as? String {
                        txt = s
                    } else if let arr = b["content"] as? [[String: Any]] {
                        txt = arr.compactMap { $0["text"] as? String }.joined(separator: "\n")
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
                default:
                    break
                }
            }
            flushMessage()
        }
        if inputItems.isEmpty {
            inputItems.append(["type": "message", "role": "user", "content": [["type": "input_text", "text": " "]]])
        }

        let instructions = systemParts.isEmpty
            ? "You are a helpful coding assistant."
            : systemParts.joined(separator: "\n\n")

        var payload: [String: Any] = [
            "model": resolvedModel,
            "instructions": instructions,
            "input": inputItems,
            "store": false,
            "stream": true
        ]
        if let effort = resolveReasoningEffort(ProxyTranslators.extractRequestedEffort(from: body), model: resolvedModel) {
            payload["reasoning"] = [
                "effort": effort,
                "summary": "auto"
            ]
        }

        if let tools = body["tools"] as? [[String: Any]], !tools.isEmpty {
            let codexTools: [[String: Any]] = tools.compactMap { t in
                guard let name = t["name"] as? String, !name.isEmpty else { return nil }
                var params: Any = t["input_schema"] ?? ["type": "object", "properties": [String: Any]()]
                if var schemaDict = params as? [String: Any], schemaDict["type"] == nil {
                    schemaDict["type"] = "object"
                    if schemaDict["properties"] == nil { schemaDict["properties"] = [String: Any]() }
                    params = schemaDict
                }
                var out: [String: Any] = [
                    "type": "function",
                    "name": name,
                    "parameters": params,
                    "strict": false
                ]
                if let desc = t["description"] as? String { out["description"] = desc }
                return out
            }
            if !codexTools.isEmpty { payload["tools"] = codexTools }
        }
        return payload
    }

    public static func openAIToCodexResponses(_ body: [String: Any], resolvedModel: String) -> [String: Any] {
        var systemParts: [String] = []
        var inputItems: [[String: Any]] = []

        let rawMessages = (body["messages"] as? [[String: Any]]) ?? []
        for msg in rawMessages {
            let role = ((msg["role"] as? String) ?? "user").lowercased()
            if role == "system" || role == "developer" {
                if let s = msg["content"] as? String, !s.isEmpty {
                    systemParts.append(s)
                } else if let arr = msg["content"] as? [[String: Any]] {
                    let j = arr.compactMap { $0["text"] as? String }.joined(separator: "\n")
                    if !j.isEmpty { systemParts.append(j) }
                }
                continue
            }
            if role == "tool" {
                let cid = (msg["tool_call_id"] as? String) ?? ""
                let outText: String
                if let s = msg["content"] as? String {
                    outText = s
                } else if let arr = msg["content"] as? [[String: Any]] {
                    outText = arr.compactMap { $0["text"] as? String }.joined(separator: "\n")
                } else {
                    outText = ""
                }
                inputItems.append([
                    "type": "function_call_output",
                    "call_id": cid,
                    "output": outText
                ])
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
                    inputItems.append([
                        "type": "function_call",
                        "call_id": (tc["id"] as? String) ?? "call_\(UUID().uuidString.prefix(12))",
                        "name": (fn["name"] as? String) ?? "tool",
                        "arguments": (fn["arguments"] as? String) ?? "{}"
                    ])
                }
            }
        }
        if inputItems.isEmpty {
            inputItems.append(["type": "message", "role": "user", "content": [["type": "input_text", "text": " "]]])
        }

        let instructions = systemParts.isEmpty ? "You are a helpful coding assistant." : systemParts.joined(separator: "\n\n")
        var payload: [String: Any] = [
            "model": resolvedModel,
            "instructions": instructions,
            "input": inputItems,
            "store": false,
            "stream": true
        ]
        if let effort = resolveReasoningEffort(ProxyTranslators.extractRequestedEffort(from: body), model: resolvedModel) {
            payload["reasoning"] = [
                "effort": effort,
                "summary": "auto"
            ]
        }
        if let tools = body["tools"] as? [[String: Any]], !tools.isEmpty {
            let codexTools: [[String: Any]] = tools.compactMap { t in
                guard let fn = t["function"] as? [String: Any],
                      let name = fn["name"] as? String, !name.isEmpty else { return nil }
                var params: Any = fn["parameters"] ?? ["type": "object", "properties": [String: Any]()]
                if var schemaDict = params as? [String: Any], schemaDict["type"] == nil {
                    schemaDict["type"] = "object"
                    if schemaDict["properties"] == nil { schemaDict["properties"] = [String: Any]() }
                    params = schemaDict
                }
                var out: [String: Any] = [
                    "type": "function",
                    "name": name,
                    "parameters": params,
                    "strict": (fn["strict"] as? Bool) ?? false
                ]
                if let desc = fn["description"] as? String { out["description"] = desc }
                return out
            }
            if !codexTools.isEmpty { payload["tools"] = codexTools }
        }
        return payload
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

        public init(requestedModel: String, messageId: String = "msg_\(UUID().uuidString.prefix(16))") {
            self.requestedModel = requestedModel
            self.messageId = messageId
        }

        private var currentToolHasArgDelta = false
        private var stopReasonOverride: String? = nil
        private var failedErrorMessage: String? = nil

        public func processEvent(_ data: Data) -> [String] {
            guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = root["type"] as? String else { return [] }
            var events: [String] = []

            switch type {
            case "response.created":
                let rid = ((root["response"] as? [String: Any])?["id"] as? String) ?? messageId
                ensureStarted(&events, id: rid)
            case "response.reasoning_summary_text.delta":
                if let delta = root["delta"] as? String, !delta.isEmpty {
                    ensureStarted(&events, id: nil)
                    if openBlockType != "thinking" {
                        closeCurrent(&events)
                        openBlockType = "thinking"
                        events.append(sse("content_block_start", [
                            "type": "content_block_start",
                            "index": blockIndex,
                            "content_block": ["type": "thinking", "thinking": ""]
                        ]))
                    }
                    events.append(sse("content_block_delta", [
                        "type": "content_block_delta",
                        "index": blockIndex,
                        "delta": ["type": "thinking_delta", "thinking": delta]
                    ]))
                }
            case "response.output_text.delta":
                if let delta = root["delta"] as? String, !delta.isEmpty {
                    ensureStarted(&events, id: nil)
                    if openBlockType != "text" {
                        closeCurrent(&events)
                        openBlockType = "text"
                        events.append(sse("content_block_start", [
                            "type": "content_block_start",
                            "index": blockIndex,
                            "content_block": ["type": "text", "text": ""]
                        ]))
                    }
                    events.append(sse("content_block_delta", [
                        "type": "content_block_delta",
                        "index": blockIndex,
                        "delta": ["type": "text_delta", "text": delta]
                    ]))
                }
            case "response.output_item.added":
                if let item = root["item"] as? [String: Any], (item["type"] as? String) == "function_call" {
                    ensureStarted(&events, id: nil)
                    closeCurrent(&events)
                    hasToolUse = true
                    openBlockType = "tool_use"
                    currentToolHasArgDelta = false
                    let cid = (item["call_id"] as? String) ?? (item["id"] as? String) ?? "toolu_\(UUID().uuidString.prefix(12))"
                    let name = (item["name"] as? String) ?? "tool"
                    events.append(sse("content_block_start", [
                        "type": "content_block_start",
                        "index": blockIndex,
                        "content_block": ["type": "tool_use", "id": cid, "name": name, "input": [String: Any]()]
                    ]))
                }
            case "response.function_call_arguments.delta":
                if let delta = root["delta"] as? String, !delta.isEmpty, openBlockType == "tool_use" {
                    currentToolHasArgDelta = true
                    events.append(sse("content_block_delta", [
                        "type": "content_block_delta",
                        "index": blockIndex,
                        "delta": ["type": "input_json_delta", "partial_json": delta]
                    ]))
                }
            case "response.output_item.done":
                if let item = root["item"] as? [String: Any], (item["type"] as? String) == "function_call", openBlockType == "tool_use" {
                    if !currentToolHasArgDelta {
                        let inlineArgs = (item["arguments"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "{}"
                        events.append(sse("content_block_delta", [
                            "type": "content_block_delta",
                            "index": blockIndex,
                            "delta": ["type": "input_json_delta", "partial_json": inlineArgs]
                        ]))
                        currentToolHasArgDelta = true
                    }
                    closeCurrent(&events)
                }
            case "response.incomplete":
                if let resp = root["response"] as? [String: Any] {
                    if let details = resp["incomplete_details"] as? [String: Any],
                       (details["reason"] as? String) == "max_output_tokens" {
                        stopReasonOverride = "max_tokens"
                    }
                    if let usage = resp["usage"] as? [String: Any] {
                        inputTokens = (usage["input_tokens"] as? NSNumber)?.intValue ?? inputTokens
                        outputTokens = (usage["output_tokens"] as? NSNumber)?.intValue ?? outputTokens
                    }
                }
            case "response.failed", "error":
                let errObj = ((root["response"] as? [String: Any])?["error"] as? [String: Any])
                    ?? (root["error"] as? [String: Any])
                let msg = (errObj?["message"] as? String) ?? (root["message"] as? String) ?? "Codex upstream error"
                failedErrorMessage = msg
                closeCurrent(&events)
                events.append(sse("error", [
                    "type": "error",
                    "error": ["type": "api_error", "message": msg]
                ]))
            case "response.completed":
                if let resp = root["response"] as? [String: Any],
                   let usage = resp["usage"] as? [String: Any] {
                    inputTokens = (usage["input_tokens"] as? NSNumber)?.intValue ?? inputTokens
                    outputTokens = (usage["output_tokens"] as? NSNumber)?.intValue ?? outputTokens
                }
            default:
                break
            }
            return events
        }

        public func finish() -> [String] {
            if failedErrorMessage != nil { return [] }
            var events: [String] = []
            ensureStarted(&events, id: nil)
            closeCurrent(&events)
            let finalStopReason = stopReasonOverride ?? (hasToolUse ? "tool_use" : "end_turn")
            var usageDict: [String: Any] = ["output_tokens": outputTokens]
            if inputTokens > 0 { usageDict["input_tokens"] = inputTokens }
            events.append(sse("message_delta", [
                "type": "message_delta",
                "delta": ["stop_reason": finalStopReason, "stop_sequence": NSNull()],
                "usage": usageDict
            ]))
            events.append(sse("message_stop", ["type": "message_stop"]))
            return events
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
        private var itemIdToToolIndex: [String: Int] = [:]
        private var outputIndexToToolIndex: [Int: Int] = [:]
        private var toolIndicesWithArgDelta: Set<Int> = []
        private var finishReasonOverride: String? = nil
        private var failedErrorMessage: String? = nil

        public init(requestedModel: String, completionId: String = "chatcmpl-\(UUID().uuidString.prefix(16))") {
            self.requestedModel = requestedModel
            self.completionId = completionId
            self.created = Int(Date().timeIntervalSince1970)
        }

        public func processEvent(_ data: Data) -> [String] {
            guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = root["type"] as? String else { return [] }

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
            case "response.output_item.added":
                guard let item = root["item"] as? [String: Any], (item["type"] as? String) == "function_call" else { return [] }
                hasToolUse = true
                toolIndex += 1
                if let itemId = (item["id"] as? String) ?? (item["call_id"] as? String) {
                    itemIdToToolIndex[itemId] = toolIndex
                }
                if let outIdx = (root["output_index"] as? NSNumber)?.intValue {
                    outputIndexToToolIndex[outIdx] = toolIndex
                }
                var d: [String: Any] = [
                    "tool_calls": [[
                        "index": toolIndex,
                        "id": (item["call_id"] as? String) ?? (item["id"] as? String) ?? "call_\(UUID().uuidString.prefix(12))",
                        "type": "function",
                        "function": ["name": (item["name"] as? String) ?? "tool", "arguments": ""]
                    ]]
                ]
                if !sentRole { d["role"] = "assistant"; sentRole = true }
                return [chunk(delta: d, finishReason: nil)]
            case "response.function_call_arguments.delta":
                guard let delta = root["delta"] as? String, !delta.isEmpty else { return [] }
                let resolvedIdx: Int
                if let itemId = root["item_id"] as? String, let mapped = itemIdToToolIndex[itemId] {
                    resolvedIdx = mapped
                } else if let outIdx = (root["output_index"] as? NSNumber)?.intValue, let mapped = outputIndexToToolIndex[outIdx] {
                    resolvedIdx = mapped
                } else {
                    resolvedIdx = toolIndex
                }
                guard resolvedIdx >= 0 else { return [] }
                toolIndicesWithArgDelta.insert(resolvedIdx)
                return [chunk(delta: ["tool_calls": [["index": resolvedIdx, "function": ["arguments": delta]]]], finishReason: nil)]
            case "response.output_item.done":
                guard let item = root["item"] as? [String: Any], (item["type"] as? String) == "function_call" else { return [] }
                let resolvedIdx: Int
                if let itemId = (item["id"] as? String) ?? (item["call_id"] as? String), let mapped = itemIdToToolIndex[itemId] {
                    resolvedIdx = mapped
                } else if let outIdx = (root["output_index"] as? NSNumber)?.intValue, let mapped = outputIndexToToolIndex[outIdx] {
                    resolvedIdx = mapped
                } else {
                    resolvedIdx = toolIndex
                }
                guard resolvedIdx >= 0, !toolIndicesWithArgDelta.contains(resolvedIdx) else { return [] }
                let inlineArgs = (item["arguments"] as? String).flatMap { $0.isEmpty ? nil : $0 } ?? "{}"
                toolIndicesWithArgDelta.insert(resolvedIdx)
                return [chunk(delta: ["tool_calls": [["index": resolvedIdx, "function": ["arguments": inlineArgs]]]], finishReason: nil)]
            case "response.incomplete":
                if let resp = root["response"] as? [String: Any],
                   let details = resp["incomplete_details"] as? [String: Any],
                   (details["reason"] as? String) == "max_output_tokens" {
                    finishReasonOverride = "length"
                }
                return []
            case "response.failed", "error":
                let errObj = ((root["response"] as? [String: Any])?["error"] as? [String: Any])
                    ?? (root["error"] as? [String: Any])
                let msg = (errObj?["message"] as? String) ?? (root["message"] as? String) ?? "Codex upstream error"
                failedErrorMessage = msg
                let payload: [String: Any] = ["error": ["message": msg, "type": "proxy_error"]]
                let d = (try? JSONSerialization.data(withJSONObject: payload)) ?? Data("{}".utf8)
                return ["data: \(String(data: d, encoding: .utf8) ?? "{}")\n\n", "data: [DONE]\n\n"]
            default:
                return []
            }
        }

        public func finish() -> [String] {
            if failedErrorMessage != nil { return [] }
            let reason = finishReasonOverride ?? (hasToolUse ? "tool_calls" : "stop")
            return [chunk(delta: [:], finishReason: reason), "data: [DONE]\n\n"]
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
        private var toolCalls: [(id: String, name: String, arguments: String)] = []
        private var inputTokens = 0
        private var outputTokens = 0

        public init() {}

        public func processEvent(_ data: Data) {
            guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
                  let type = root["type"] as? String else { return }

            switch type {
            case "response.created":
                if let resp = root["response"] as? [String: Any], let id = resp["id"] as? String {
                    responseId = id
                }
            case "response.reasoning_summary_text.delta":
                if let d = root["delta"] as? String { thoughtParts.append(d) }
            case "response.output_text.delta":
                if let d = root["delta"] as? String { textParts.append(d) }
            case "response.output_item.done":
                if let item = root["item"] as? [String: Any], (item["type"] as? String) == "function_call" {
                    let cid = (item["call_id"] as? String) ?? "call_\(UUID().uuidString.prefix(12))"
                    let name = (item["name"] as? String) ?? "tool"
                    let args = (item["arguments"] as? String) ?? "{}"
                    toolCalls.append((cid, name, args))
                }
            case "response.completed":
                if let resp = root["response"] as? [String: Any],
                   let usage = resp["usage"] as? [String: Any] {
                    inputTokens = (usage["input_tokens"] as? NSNumber)?.intValue ?? inputTokens
                    outputTokens = (usage["output_tokens"] as? NSNumber)?.intValue ?? outputTokens
                }
            default:
                break
            }
        }

        public func buildAnthropicJSON(requestedModel: String) -> Data {
            var blocks: [[String: Any]] = []
            let thoughts = thoughtParts.joined()
            if !thoughts.isEmpty { blocks.append(["type": "thinking", "thinking": thoughts]) }
            let text = textParts.joined()
            if !text.isEmpty { blocks.append(["type": "text", "text": text]) }
            for tc in toolCalls {
                let inputObj = (try? JSONSerialization.jsonObject(with: Data(tc.arguments.utf8)) as? [String: Any]) ?? [:]
                blocks.append(["type": "tool_use", "id": tc.id, "name": tc.name, "input": inputObj])
            }
            if blocks.isEmpty { blocks.append(["type": "text", "text": ""]) }
            let obj: [String: Any] = [
                "id": responseId ?? "msg_\(UUID().uuidString.prefix(16))",
                "type": "message",
                "role": "assistant",
                "model": requestedModel,
                "content": blocks,
                "stop_reason": toolCalls.isEmpty ? "end_turn" : "tool_use",
                "stop_sequence": NSNull(),
                "usage": ["input_tokens": inputTokens, "output_tokens": outputTokens]
            ]
            return (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
        }

        public func buildOpenAIJSON(requestedModel: String) -> Data {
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
                        "function": ["name": tc.name, "arguments": tc.arguments]
                    ]
                }
            }
            let obj: [String: Any] = [
                "id": responseId ?? "chatcmpl-\(UUID().uuidString.prefix(16))",
                "object": "chat.completion",
                "created": Int(Date().timeIntervalSince1970),
                "model": requestedModel,
                "choices": [[
                    "index": 0,
                    "message": msg,
                    "finish_reason": toolCalls.isEmpty ? "stop" : "tool_calls"
                ]],
                "usage": [
                    "prompt_tokens": inputTokens,
                    "completion_tokens": outputTokens,
                    "total_tokens": inputTokens + outputTokens
                ]
            ]
            return (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
        }
    }
}
