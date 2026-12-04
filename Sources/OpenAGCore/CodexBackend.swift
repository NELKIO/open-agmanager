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

    private let lock = NSLock()
    public let fileURL: URL
    private let homeDirectory: URL

    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 30
        cfg.timeoutIntervalForResource = 60
        return URLSession(configuration: cfg)
    }()

    public static var defaultFileURL: URL {
        let appSupport = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        return appSupport
            .appendingPathComponent("OpenAGPatcher", isDirectory: true)
            .appendingPathComponent("codex_auth.json")
    }

    public init(
        fileURL: URL = CodexAuthStore.defaultFileURL,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) {
        self.fileURL = fileURL
        self.homeDirectory = homeDirectory
    }

    public func loadBestAvailable() -> CodexAuthData? {
        lock.lock()
        defer { lock.unlock() }

        var candidates: [CodexAuthData] = []
        if let own = readOwnFileLocked() {
            candidates.append(own)
        }
        if let ccp = Self.parseCCPAuthFile(homeDirectory.appendingPathComponent(".config/claude-code-proxy/codex/auth.json")) {
            candidates.append(ccp)
        }
        if let cli = Self.parseCodexCLIAuthFile(homeDirectory.appendingPathComponent(".codex/auth.json")) {
            candidates.append(cli)
        }
        guard let best = candidates.max(by: { $0.expiresAt < $1.expiresAt }) else {
            return nil
        }
        // Persist best candidate into our own store if ours was missing or older
        if readOwnFileLocked()?.expiresAt ?? -1 < best.expiresAt {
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

    public func ensureFreshAuth() async throws -> CodexAuthData {
        guard let current = loadBestAvailable() else {
            throw CodexError.notAuthenticated
        }
        if !current.isExpiredOrExpiringSoon {
            return current
        }
        guard !current.refreshToken.isEmpty else {
            throw CodexError.refreshFailed("Missing refresh_token")
        }
        let refreshed = try await Self.refreshOAuthToken(current)
        try save(refreshed)
        return refreshed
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
        let dir = fileURL.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let data = try enc.encode(auth)
        let tmp = dir.appendingPathComponent(".codex_auth.json.tmp.\(UUID().uuidString)")
        try data.write(to: tmp, options: .atomic)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: tmp.path)
        _ = try FileManager.default.replaceItemAt(fileURL, withItemAt: tmp)
        try? FileManager.default.setAttributes([.posixPermissions: 0o600], ofItemAtPath: fileURL.path)
    }
}

// MARK: - Codex Responses API Translators

public enum CodexTranslators {
    public static func resolveCodexModel(_ requested: String, defaultModel: String = "gpt-6.2-sol") -> String {
        var clean = requested.trimmingCharacters(in: .whitespacesAndNewlines)
        if let bracket = clean.firstIndex(of: "[") {
            clean = String(clean[..<bracket])
        }
        let lower = clean.lowercased()
        guard !lower.isEmpty else { return defaultModel }
        if lower.hasPrefix("gpt-") || lower.hasPrefix("o1") || lower.hasPrefix("o3") || lower.hasPrefix("o4") || lower.hasPrefix("codex") {
            return clean
        }
        if lower.contains("haiku") {
            return "gpt-6-luna"
        }
        return defaultModel
    }

    public static func anthropicToCodexResponses(_ body: [String: Any], resolvedModel: String) -> [String: Any] {
        var instructions = ""
        if let sysStr = body["system"] as? String, !sysStr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            instructions = sysStr
        } else if let sysBlocks = body["system"] as? [[String: Any]] {
            instructions = sysBlocks.compactMap { $0["text"] as? String }.joined(separator: "\n\n")
        }
        if instructions.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            instructions = "You are a helpful coding assistant."
        }

        var inputItems: [[String: Any]] = []
        let rawMessages = (body["messages"] as? [[String: Any]]) ?? []
        for msg in rawMessages {
            let role = (msg["role"] as? String) ?? "user"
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
                    let argsData = (try? JSONSerialization.data(withJSONObject: b["input"] ?? [String: Any]())) ?? Data("{}".utf8)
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
                    inputItems.append([
                        "type": "function_call_output",
                        "call_id": tid,
                        "output": txt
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

        var payload: [String: Any] = [
            "model": resolvedModel,
            "instructions": instructions,
            "input": inputItems,
            "store": false,
            "stream": true
        ]

        if let tools = body["tools"] as? [[String: Any]], !tools.isEmpty {
            let codexTools: [[String: Any]] = tools.compactMap { t in
                guard let name = t["name"] as? String, !name.isEmpty else { return nil }
                var out: [String: Any] = [
                    "type": "function",
                    "name": name,
                    "parameters": t["input_schema"] ?? ["type": "object", "properties": [String: Any]()]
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
                let outText = (msg["content"] as? String) ?? ""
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
        if let tools = body["tools"] as? [[String: Any]], !tools.isEmpty {
            let codexTools: [[String: Any]] = tools.compactMap { t in
                guard let fn = t["function"] as? [String: Any],
                      let name = fn["name"] as? String, !name.isEmpty else { return nil }
                var out: [String: Any] = [
                    "type": "function",
                    "name": name,
                    "parameters": fn["parameters"] ?? ["type": "object", "properties": [String: Any]()]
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
                    events.append(sse("content_block_delta", [
                        "type": "content_block_delta",
                        "index": blockIndex,
                        "delta": ["type": "input_json_delta", "partial_json": delta]
                    ]))
                }
            case "response.output_item.done":
                if let item = root["item"] as? [String: Any], (item["type"] as? String) == "function_call" {
                    closeCurrent(&events)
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
            return events
        }

        public func finish() -> [String] {
            var events: [String] = []
            ensureStarted(&events, id: nil)
            closeCurrent(&events)
            events.append(sse("message_delta", [
                "type": "message_delta",
                "delta": ["stop_reason": hasToolUse ? "tool_use" : "end_turn", "stop_sequence": NSNull()],
                "usage": ["output_tokens": outputTokens]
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
                var d: [String: Any] = [
                    "tool_calls": [[
                        "index": toolIndex,
                        "id": (item["call_id"] as? String) ?? "call_\(UUID().uuidString.prefix(12))",
                        "type": "function",
                        "function": ["name": (item["name"] as? String) ?? "tool", "arguments": ""]
                    ]]
                ]
                if !sentRole { d["role"] = "assistant"; sentRole = true }
                return [chunk(delta: d, finishReason: nil)]
            case "response.function_call_arguments.delta":
                guard let delta = root["delta"] as? String, !delta.isEmpty else { return [] }
                return [chunk(delta: ["tool_calls": [["index": max(0, toolIndex), "function": ["arguments": delta]]]], finishReason: nil)]
            default:
                return []
            }
        }

        public func finish() -> [String] {
            return [chunk(delta: [:], finishReason: hasToolUse ? "tool_calls" : "stop"), "data: [DONE]\n\n"]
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
