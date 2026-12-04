import Foundation
import Darwin

public enum LocalProxyError: LocalizedError, Sendable {
    case bindFailed(port: Int, errno: Int32)
    case alreadyRunning

    public var errorDescription: String? {
        switch self {
        case .bindFailed(let port, let code):
            return "Failed to bind 127.0.0.1:\(port) (errno \(code): \(String(cString: strerror(code))))"
        case .alreadyRunning:
            return "Proxy server is already running"
        }
    }
}

public final class LocalProxyServer: @unchecked Sendable {
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var running: Bool = false
    private var currentConfig: ProxyConfig
    private var currentAccounts: [ManagedAccount]
    private var boundPort: UInt16 = 0
    private let codexStore: CodexAuthStore

    public var onRequestLog: (@Sendable (ProxyRequestLog) -> Void)?
    public var onAccountTokenRefreshed: (@Sendable (ManagedAccount) -> Void)?

    private static let antigravityStreamEndpoints: [URL] = [
        URL(string: "https://daily-cloudcode-pa.googleapis.com/v1internal:streamGenerateContent?alt=sse")!,
        URL(string: "https://daily-cloudcode-pa.sandbox.googleapis.com/v1internal:streamGenerateContent?alt=sse")!
    ]

    private static let antigravityGenerateEndpoints: [URL] = [
        URL(string: "https://daily-cloudcode-pa.googleapis.com/v1internal:generateContent")!,
        URL(string: "https://daily-cloudcode-pa.sandbox.googleapis.com/v1internal:generateContent")!
    ]

    private static let upstreamSession: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 120
        cfg.timeoutIntervalForResource = 300
        return URLSession(configuration: cfg)
    }()

    public init(
        config: ProxyConfig = ProxyConfig(),
        accounts: [ManagedAccount] = [],
        codexStore: CodexAuthStore = CodexAuthStore()
    ) {
        self.currentConfig = config
        self.currentAccounts = accounts
        self.codexStore = codexStore
    }

    public var isRunning: Bool {
        lock.lock()
        defer { lock.unlock() }
        return running
    }

    public var activePort: UInt16 {
        lock.lock()
        defer { lock.unlock() }
        return boundPort
    }

    public func updateConfig(_ config: ProxyConfig) {
        lock.lock()
        self.currentConfig = config
        lock.unlock()
    }

    public func updateAccounts(_ accounts: [ManagedAccount]) {
        lock.lock()
        self.currentAccounts = accounts
        lock.unlock()
    }

    private func snapshotState() -> (config: ProxyConfig, accounts: [ManagedAccount]) {
        lock.lock()
        defer { lock.unlock() }
        return (currentConfig, currentAccounts)
    }

    // MARK: - Start / Stop

    public func start(port overridePort: Int? = nil) throws {
        lock.lock()
        if running {
            lock.unlock()
            throw LocalProxyError.alreadyRunning
        }
        let targetPort = overridePort ?? currentConfig.port
        lock.unlock()

        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw LocalProxyError.bindFailed(port: targetPort, errno: errno)
        }

        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var noSigPipe: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(targetPort).bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if bindRes != 0 {
            let err = errno
            Darwin.close(fd)
            throw LocalProxyError.bindFailed(port: targetPort, errno: err)
        }

        if Darwin.listen(fd, 64) != 0 {
            let err = errno
            Darwin.close(fd)
            throw LocalProxyError.bindFailed(port: targetPort, errno: err)
        }

        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &boundLen)
            }
        }
        let actualPort = UInt16(bigEndian: boundAddr.sin_port)

        lock.lock()
        self.listenFD = fd
        self.boundPort = actualPort
        self.running = true
        lock.unlock()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.acceptLoop(listenFD: fd)
        }
    }

    public func stop() {
        lock.lock()
        let fd = listenFD
        listenFD = -1
        running = false
        boundPort = 0
        lock.unlock()

        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }

    deinit {
        stop()
    }

    private func acceptLoop(listenFD: Int32) {
        while isRunning {
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let clientFD = withUnsafeMutablePointer(to: &clientAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.accept(listenFD, sa, &clientLen)
                }
            }
            if clientFD < 0 {
                if !isRunning { break }
                if errno == EINTR { continue }
                usleep(10_000)
                continue
            }

            var noSigPipe: Int32 = 1
            setsockopt(clientFD, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            var tv = timeval(tv_sec: 120, tv_usec: 0)
            setsockopt(clientFD, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
            setsockopt(clientFD, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))

            Task.detached(priority: .userInitiated) { [weak self] in
                defer { Darwin.close(clientFD) }
                guard let self else { return }
                await self.handleConnection(fd: clientFD)
            }
        }
    }

    // MARK: - HTTP Parsing & Routing

    private struct HTTPRequest {
        let method: String
        let path: String
        let headers: [String: String] // lowercased keys
        let body: Data
    }

    private func handleConnection(fd: Int32) async {
        let startTime = CFAbsoluteTimeGetCurrent()
        guard let req = readHTTPRequest(fd: fd) else {
            writeJSONResponse(fd: fd, status: 400, body: Data("{\"error\":\"Malformed HTTP request\"}".utf8))
            return
        }

        let cleanPath = req.path.components(separatedBy: "?").first ?? req.path
        let (config, accounts) = snapshotState()

        if req.method == "OPTIONS" {
            writeRawResponse(
                fd: fd,
                status: 204,
                statusText: "No Content",
                headers: [
                    "Access-Control-Allow-Origin": "*",
                    "Access-Control-Allow-Methods": "GET, POST, OPTIONS",
                    "Access-Control-Allow-Headers": "Authorization, Content-Type, x-api-key, anthropic-version, anthropic-beta"
                ],
                body: Data()
            )
            return
        }

        // Health check (always open locally)
        if req.method == "GET" && (cleanPath == "/health" || cleanPath == "/") {
            let healthyCount = accounts.filter(\.isHealthyForUse).count
            let respObj: [String: Any] = [
                "status": "ok",
                "port": Int(activePort),
                "accounts": accounts.count,
                "healthy_accounts": healthyCount
            ]
            let data = (try? JSONSerialization.data(withJSONObject: respObj)) ?? Data("{\"status\":\"ok\"}".utf8)
            writeJSONResponse(fd: fd, status: 200, body: data)
            return
        }

        // Optional API key check
        if config.requireAuth && !config.apiKey.isEmpty {
            let provided = extractAPIKey(from: req.headers)
            if provided != config.apiKey {
                writeErrorJSON(fd: fd, status: 401, message: "Invalid API key", isAnthropic: cleanPath.contains("messages"))
                return
            }
        }

        // GET /v1/models and GET /v1/models/:id
        if req.method == "GET" && (cleanPath == "/v1/models" || cleanPath == "/models") {
            let data = ProxyTranslators.buildModelsListResponse(accounts: accounts, config: config)
            writeJSONResponse(fd: fd, status: 200, body: data)
            return
        }
        if req.method == "GET" && (cleanPath.hasPrefix("/v1/models/") || cleanPath.hasPrefix("/models/")) {
            let modelId = cleanPath.components(separatedBy: "/").last ?? ""
            let catalog = config.catalogModels(accounts: accounts)
            if let found = catalog.first(where: { $0.id.lowercased() == modelId.lowercased() }) {
                let obj: [String: Any] = [
                    "id": found.id,
                    "object": "model",
                    "type": "model",
                    "display_name": "\(found.name) · \(found.providerLabel)",
                    "created": Int(Date().timeIntervalSince1970),
                    "owned_by": found.providerLabel
                ]
                let data = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{}".utf8)
                writeJSONResponse(fd: fd, status: 200, body: data)
                return
            }
            writeErrorJSON(fd: fd, status: 404, message: "Model not found: \(modelId)", isAnthropic: false)
            return
        }

        // POST /v1/messages/count_tokens (Claude Code helper)
        if req.method == "POST" && (cleanPath == "/v1/messages/count_tokens" || cleanPath == "/messages/count_tokens") {
            let est = max(1, req.body.count / 4)
            writeJSONResponse(fd: fd, status: 200, body: Data("{\"input_tokens\":\(est)}".utf8))
            return
        }

        let isAnthropic = (cleanPath == "/v1/messages" || cleanPath == "/messages")
        let isOpenAI = (cleanPath == "/v1/chat/completions" || cleanPath == "/chat/completions")

        guard req.method == "POST" && (isAnthropic || isOpenAI) else {
            writeErrorJSON(fd: fd, status: 404, message: "Unsupported route: \(req.method) \(cleanPath)", isAnthropic: isAnthropic)
            return
        }

        guard let bodyObj = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any] else {
            writeErrorJSON(fd: fd, status: 400, message: "Invalid JSON body", isAnthropic: isAnthropic)
            return
        }

        let requestedModel = (bodyObj["model"] as? String) ?? ""
        let isStream = (bodyObj["stream"] as? Bool) == true
        let route = config.resolveRoute(for: requestedModel)

        if route.targetId == ProxyConfig.antigravityTargetId {
            guard config.antigravityEnabled else {
                writeErrorJSON(fd: fd, status: 503, message: "Antigravity Account Pool is disabled", isAnthropic: isAnthropic)
                return
            }
            let resolvedModel = ProxyTranslators.resolveAntigravityModel(
                route.mappedModel,
                defaultModel: config.defaultAntigravityModel
            )
            await handleAntigravityRequest(
                fd: fd,
                bodyObj: bodyObj,
                requestedModel: requestedModel.isEmpty ? resolvedModel : requestedModel,
                resolvedModel: resolvedModel,
                isAnthropic: isAnthropic,
                isStream: isStream,
                accounts: accounts,
                path: cleanPath,
                startTime: startTime
            )
        } else if route.targetId == ProxyConfig.codexTargetId {
            guard config.codexEnabled else {
                writeErrorJSON(fd: fd, status: 503, message: "Native Codex backend is disabled", isAnthropic: isAnthropic)
                return
            }
            let resolvedModel = CodexTranslators.resolveCodexModel(
                route.mappedModel,
                defaultModel: config.defaultCodexModel
            )
            await handleCodexRequest(
                fd: fd,
                bodyObj: bodyObj,
                requestedModel: requestedModel.isEmpty ? resolvedModel : requestedModel,
                resolvedModel: resolvedModel,
                isAnthropic: isAnthropic,
                isStream: isStream,
                path: cleanPath,
                startTime: startTime
            )
        } else if let provider = config.provider(for: route.targetId) {
            await handleCustomProviderRequest(
                fd: fd,
                provider: provider,
                originalBodyObj: bodyObj,
                originalHeaders: req.headers,
                requestedModel: requestedModel,
                mappedModel: route.mappedModel,
                isAnthropic: isAnthropic,
                isStream: isStream,
                path: cleanPath,
                startTime: startTime
            )
        } else {
            writeErrorJSON(fd: fd, status: 503, message: "No enabled upstream provider available", isAnthropic: isAnthropic)
        }
    }

    // MARK: - Antigravity Pool Execution (with automatic failover)

    private func handleAntigravityRequest(
        fd: Int32,
        bodyObj: [String: Any],
        requestedModel: String,
        resolvedModel: String,
        isAnthropic: Bool,
        isStream: Bool,
        accounts: [ManagedAccount],
        path: String,
        startTime: CFAbsoluteTime
    ) async {
        let ranked = AccountRotation.rankedHealthyAccounts(accounts, modelHint: resolvedModel)
        guard !ranked.isEmpty else {
            let msg = "No healthy Antigravity accounts available"
            writeErrorJSON(fd: fd, status: 503, message: msg, isAnthropic: isAnthropic)
            emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: resolvedModel, route: "Antigravity Pool", status: 503, startTime: startTime, error: msg)
            return
        }

        var lastStatus = 502
        var lastErrorMsg = "All Antigravity accounts failed"

        for candidate in ranked {
            var account = candidate
            do {
                if account.token.isExpiredOrExpiringSoon {
                    let refreshed = try await GoogleAPIClient.refreshAccessToken(refreshToken: account.token.refreshToken)
                    account.token = refreshed
                    updateCachedAccount(account)
                    onAccountTokenRefreshed?(account)
                }
            } catch {
                lastStatus = 401
                lastErrorMsg = "Token refresh failed for \(account.email): \(error.localizedDescription)"
                continue
            }

            let envelope = isAnthropic
                ? ProxyTranslators.anthropicToAntigravity(body: bodyObj, resolvedModel: resolvedModel, projectId: account.quota?.projectId)
                : ProxyTranslators.openAIToAntigravity(body: bodyObj, resolvedModel: resolvedModel, projectId: account.quota?.projectId)

            guard let payloadData = try? JSONSerialization.data(withJSONObject: envelope) else {
                writeErrorJSON(fd: fd, status: 500, message: "Failed to encode upstream payload", isAnthropic: isAnthropic)
                return
            }

            let endpoints = isStream ? Self.antigravityStreamEndpoints : Self.antigravityGenerateEndpoints
            var shouldTryNextAccount = false

            for endpoint in endpoints {
                var urlReq = URLRequest(url: endpoint)
                urlReq.httpMethod = "POST"
                urlReq.setValue("Bearer \(account.token.accessToken)", forHTTPHeaderField: "Authorization")
                urlReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
                urlReq.setValue(GoogleAPIClient.cliUserAgent, forHTTPHeaderField: "User-Agent")
                urlReq.httpBody = payloadData

                do {
                    if isStream {
                        let (bytes, resp) = try await Self.upstreamSession.bytes(for: urlReq)
                        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                        if status == 429 || status == 403 || status == 401 || status >= 500 {
                            var errBytes = Data()
                            for try await b in bytes {
                                errBytes.append(b)
                                if errBytes.count >= 1024 { break }
                            }
                            lastStatus = status
                            lastErrorMsg = String(data: errBytes, encoding: .utf8) ?? "HTTP \(status)"
                            shouldTryNextAccount = true
                            break
                        }
                        guard (200..<300).contains(status) else {
                            var errBytes = Data()
                            for try await b in bytes { errBytes.append(b) }
                            let errStr = String(data: errBytes, encoding: .utf8) ?? "HTTP \(status)"
                            writeErrorJSON(fd: fd, status: status, message: errStr, isAnthropic: isAnthropic)
                            emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: resolvedModel, route: account.email, status: status, startTime: startTime, error: String(errStr.prefix(120)))
                            return
                        }

                        // Stream SSE chunks directly to client
                        writeSSEHeaders(fd: fd)
                        let anthropicConv = isAnthropic ? ProxyTranslators.AnthropicSSEConverter(requestedModel: requestedModel) : nil
                        let openAIConv = isAnthropic ? nil : ProxyTranslators.OpenAISSEConverter(requestedModel: requestedModel)

                        var lineBuffer = Data()
                        for try await byte in bytes {
                            if byte == 0x0A { // '\n'
                                let line = String(data: lineBuffer, encoding: .utf8)?
                                    .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                                lineBuffer.removeAll(keepingCapacity: true)
                                if line.hasPrefix("data:") {
                                    let jsonStr = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                                    if !jsonStr.isEmpty && jsonStr != "[DONE]",
                                       let chunkData = jsonStr.data(using: .utf8) {
                                        let outEvents = isAnthropic
                                            ? (anthropicConv?.processAntigravityChunk(chunkData) ?? [])
                                            : (openAIConv?.processAntigravityChunk(chunkData) ?? [])
                                        for ev in outEvents {
                                            writeChunkedData(fd: fd, data: Data(ev.utf8))
                                        }
                                    }
                                }
                            } else {
                                lineBuffer.append(byte)
                            }
                        }
                        let finalEvents = isAnthropic
                            ? (anthropicConv?.finish() ?? [])
                            : (openAIConv?.finish() ?? [])
                        for ev in finalEvents {
                            writeChunkedData(fd: fd, data: Data(ev.utf8))
                        }
                        finishChunkedStream(fd: fd)
                        emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: resolvedModel, route: account.email, status: 200, startTime: startTime)
                        return
                    } else {
                        let (data, resp) = try await Self.upstreamSession.data(for: urlReq)
                        let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
                        if status == 429 || status == 403 || status == 401 || status >= 500 {
                            lastStatus = status
                            lastErrorMsg = String(data: data, encoding: .utf8) ?? "HTTP \(status)"
                            shouldTryNextAccount = true
                            break
                        }
                        guard (200..<300).contains(status) else {
                            let errStr = String(data: data, encoding: .utf8) ?? "HTTP \(status)"
                            writeErrorJSON(fd: fd, status: status, message: errStr, isAnthropic: isAnthropic)
                            emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: resolvedModel, route: account.email, status: status, startTime: startTime, error: String(errStr.prefix(120)))
                            return
                        }

                        let translated = isAnthropic
                            ? ProxyTranslators.antigravityToAnthropicResponse(data, requestedModel: requestedModel)
                            : ProxyTranslators.antigravityToOpenAIResponse(data, requestedModel: requestedModel)
                        writeJSONResponse(fd: fd, status: 200, body: translated)
                        emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: resolvedModel, route: account.email, status: 200, startTime: startTime)
                        return
                    }
                } catch {
                    lastStatus = 502
                    lastErrorMsg = error.localizedDescription
                    shouldTryNextAccount = true
                    break
                }
            }
            if !shouldTryNextAccount { break }
        }

        writeErrorJSON(fd: fd, status: lastStatus, message: String(lastErrorMsg.prefix(400)), isAnthropic: isAnthropic)
        emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: resolvedModel, route: "Antigravity Pool", status: lastStatus, startTime: startTime, error: String(lastErrorMsg.prefix(120)))
    }

    // MARK: - Native Codex (ChatGPT Subscription Responses API)

    private func handleCodexRequest(
        fd: Int32,
        bodyObj: [String: Any],
        requestedModel: String,
        resolvedModel: String,
        isAnthropic: Bool,
        isStream: Bool,
        path: String,
        startTime: CFAbsoluteTime
    ) async {
        var auth: CodexAuthData
        do {
            auth = try await codexStore.ensureFreshAuth()
        } catch {
            writeErrorJSON(fd: fd, status: 401, message: error.localizedDescription, isAnthropic: isAnthropic)
            emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: resolvedModel, route: "Native Codex", status: 401, startTime: startTime, error: error.localizedDescription)
            return
        }

        let payloadObj = isAnthropic
            ? CodexTranslators.anthropicToCodexResponses(bodyObj, resolvedModel: resolvedModel)
            : CodexTranslators.openAIToCodexResponses(bodyObj, resolvedModel: resolvedModel)

        guard let payloadData = try? JSONSerialization.data(withJSONObject: payloadObj) else {
            writeErrorJSON(fd: fd, status: 500, message: "Failed to encode Codex payload", isAnthropic: isAnthropic)
            return
        }

        for attempt in 0..<2 {
            var req = URLRequest(url: CodexAuthStore.responsesEndpoint)
            req.httpMethod = "POST"
            req.setValue("Bearer \(auth.accessToken)", forHTTPHeaderField: "Authorization")
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
            req.setValue("codex_cli_rs/0.1.0 (Mac OS 15.0; arm64)", forHTTPHeaderField: "User-Agent")
            req.setValue("codex_cli_rs", forHTTPHeaderField: "originator")
            if let acct = auth.accountId, !acct.isEmpty {
                req.setValue(acct, forHTTPHeaderField: "chatgpt-account-id")
            }
            req.httpBody = payloadData

            let routeLabel = "Codex (\(auth.email ?? "ChatGPT"))"
            do {
                let (bytes, resp) = try await Self.upstreamSession.bytes(for: req)
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 502

                if status == 401 && attempt == 0 && !auth.refreshToken.isEmpty {
                    // Force refresh once on 401 and persist rotated refresh_token
                    if let refreshed = try? await CodexAuthStore.refreshOAuthToken(auth) {
                        try? codexStore.save(refreshed)
                        auth = refreshed
                        continue
                    }
                }

                guard (200..<300).contains(status) else {
                    var errData = Data()
                    for try await b in bytes { errData.append(b) }
                    let errStr = String(data: errData, encoding: .utf8) ?? "Codex HTTP \(status)"
                    writeErrorJSON(fd: fd, status: status, message: String(errStr.prefix(400)), isAnthropic: isAnthropic)
                    emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: resolvedModel, route: routeLabel, status: status, startTime: startTime, error: String(errStr.prefix(120)))
                    return
                }

                if isStream {
                    writeSSEHeaders(fd: fd)
                    let aConv = isAnthropic ? CodexTranslators.CodexToAnthropicSSEConverter(requestedModel: requestedModel) : nil
                    let oConv = isAnthropic ? nil : CodexTranslators.CodexToOpenAISSEConverter(requestedModel: requestedModel)

                    var lineBuf = Data()
                    for try await byte in bytes {
                        if byte == 0x0A {
                            let line = String(data: lineBuf, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                            lineBuf.removeAll(keepingCapacity: true)
                            if line.hasPrefix("data:") {
                                let jsonStr = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                                if !jsonStr.isEmpty && jsonStr != "[DONE]", let d = jsonStr.data(using: .utf8) {
                                    let outEvents = isAnthropic
                                        ? (aConv?.processEvent(d) ?? [])
                                        : (oConv?.processEvent(d) ?? [])
                                    for ev in outEvents {
                                        writeChunkedData(fd: fd, data: Data(ev.utf8))
                                    }
                                }
                            }
                        } else {
                            lineBuf.append(byte)
                        }
                    }
                    let finalEvents = isAnthropic ? (aConv?.finish() ?? []) : (oConv?.finish() ?? [])
                    for ev in finalEvents {
                        writeChunkedData(fd: fd, data: Data(ev.utf8))
                    }
                    finishChunkedStream(fd: fd)
                } else {
                    let agg = CodexTranslators.CodexResponseAggregator()
                    var lineBuf = Data()
                    for try await byte in bytes {
                        if byte == 0x0A {
                            let line = String(data: lineBuf, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                            lineBuf.removeAll(keepingCapacity: true)
                            if line.hasPrefix("data:") {
                                let jsonStr = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                                if !jsonStr.isEmpty && jsonStr != "[DONE]", let d = jsonStr.data(using: .utf8) {
                                    agg.processEvent(d)
                                }
                            }
                        } else {
                            lineBuf.append(byte)
                        }
                    }
                    let outData = isAnthropic
                        ? agg.buildAnthropicJSON(requestedModel: requestedModel)
                        : agg.buildOpenAIJSON(requestedModel: requestedModel)
                    writeJSONResponse(fd: fd, status: 200, body: outData)
                }

                emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: resolvedModel, route: routeLabel, status: 200, startTime: startTime)
                return
            } catch {
                writeErrorJSON(fd: fd, status: 502, message: error.localizedDescription, isAnthropic: isAnthropic)
                emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: resolvedModel, route: routeLabel, status: 502, startTime: startTime, error: error.localizedDescription)
                return
            }
        }
    }

    // MARK: - Custom Provider Forwarding (Same-Protocol Passthrough + Cross-Protocol Translation)

    private func handleCustomProviderRequest(
        fd: Int32,
        provider: CustomAPIProvider,
        originalBodyObj: [String: Any],
        originalHeaders: [String: String],
        requestedModel: String,
        mappedModel: String,
        isAnthropic: Bool,
        isStream: Bool,
        path: String,
        startTime: CFAbsoluteTime
    ) async {
        let clientProtocol: ProviderProtocol = isAnthropic ? .anthropic : .openai
        let upstreamIsAnthropic = (provider.protocolKind == .anthropic)
        let needsCrossTranslation = (clientProtocol != provider.protocolKind)

        let targetURLStr: String
        let base = provider.normalizedBaseURL
        if upstreamIsAnthropic {
            targetURLStr = base.hasSuffix("/v1") ? "\(base)/messages" : "\(base)/v1/messages"
        } else {
            targetURLStr = base.hasSuffix("/v1") ? "\(base)/chat/completions" : "\(base)/v1/chat/completions"
        }
        guard let targetURL = URL(string: targetURLStr) else {
            writeErrorJSON(fd: fd, status: 500, message: "Invalid provider base URL: \(base)", isAnthropic: isAnthropic)
            return
        }

        let effectiveModel = mappedModel.isEmpty ? provider.defaultModel : mappedModel
        let forwardBody: [String: Any]
        if !needsCrossTranslation {
            var copy = isAnthropic
                ? ProxyTranslators.sanitizeAnthropicHistoryForPassthrough(originalBodyObj)
                : originalBodyObj
            if !effectiveModel.isEmpty { copy["model"] = effectiveModel }
            forwardBody = copy
        } else if isAnthropic && !upstreamIsAnthropic {
            // Anthropic client -> OpenAI upstream (e.g. Claude Code / Pi -> DeepSeek)
            forwardBody = ProxyTranslators.anthropicRequestToOpenAI(
                originalBodyObj,
                model: effectiveModel.isEmpty ? provider.defaultModel : effectiveModel,
                stream: isStream
            )
        } else {
            // OpenAI client -> Anthropic upstream (e.g. OpenCode -> Local Codex / SKD)
            forwardBody = ProxyTranslators.openAIRequestToAnthropic(
                originalBodyObj,
                model: effectiveModel.isEmpty ? provider.defaultModel : effectiveModel,
                stream: isStream
            )
        }

        guard let payloadData = try? JSONSerialization.data(withJSONObject: forwardBody) else {
            writeErrorJSON(fd: fd, status: 500, message: "Failed to encode body", isAnthropic: isAnthropic)
            return
        }

        var req = URLRequest(url: targetURL)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        if upstreamIsAnthropic {
            if !provider.apiKey.isEmpty {
                req.setValue(provider.apiKey, forHTTPHeaderField: "x-api-key")
                req.setValue("Bearer \(provider.apiKey)", forHTTPHeaderField: "Authorization")
            }
            req.setValue(originalHeaders["anthropic-version"] ?? "2023-06-01", forHTTPHeaderField: "anthropic-version")
            if let beta = originalHeaders["anthropic-beta"] {
                req.setValue(beta, forHTTPHeaderField: "anthropic-beta")
            }
        } else {
            if !provider.apiKey.isEmpty {
                req.setValue("Bearer \(provider.apiKey)", forHTTPHeaderField: "Authorization")
            }
        }
        req.httpBody = payloadData

        do {
            if isStream {
                let (bytes, resp) = try await Self.upstreamSession.bytes(for: req)
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 502
                if !(200..<300).contains(status) {
                    var errData = Data()
                    for try await b in bytes { errData.append(b) }
                    let errStr = String(data: errData, encoding: .utf8) ?? "Upstream HTTP \(status)"
                    if needsCrossTranslation {
                        writeErrorJSON(fd: fd, status: status, message: errStr, isAnthropic: isAnthropic)
                    } else {
                        writeJSONResponse(fd: fd, status: status, body: errData)
                    }
                    emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: effectiveModel, route: provider.name, status: status, startTime: startTime, error: "Upstream HTTP \(status)")
                    return
                }
                writeSSEHeaders(fd: fd)
                if !needsCrossTranslation {
                    var chunk = Data()
                    for try await byte in bytes {
                        chunk.append(byte)
                        if byte == 0x0A || chunk.count >= 2048 {
                            writeChunkedData(fd: fd, data: chunk)
                            chunk.removeAll(keepingCapacity: true)
                        }
                    }
                    if !chunk.isEmpty {
                        writeChunkedData(fd: fd, data: chunk)
                    }
                } else if isAnthropic && !upstreamIsAnthropic {
                    // OpenAI SSE -> Anthropic SSE
                    let conv = ProxyTranslators.OpenAIToAnthropicSSEConverter(requestedModel: requestedModel.isEmpty ? effectiveModel : requestedModel)
                    var lineBuf = Data()
                    for try await byte in bytes {
                        if byte == 0x0A {
                            let line = String(data: lineBuf, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                            lineBuf.removeAll(keepingCapacity: true)
                            if line.hasPrefix("data:") {
                                let jsonStr = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                                if !jsonStr.isEmpty && jsonStr != "[DONE]", let d = jsonStr.data(using: .utf8) {
                                    for ev in conv.processOpenAIChunk(d) {
                                        writeChunkedData(fd: fd, data: Data(ev.utf8))
                                    }
                                }
                            }
                        } else {
                            lineBuf.append(byte)
                        }
                    }
                    for ev in conv.finish() {
                        writeChunkedData(fd: fd, data: Data(ev.utf8))
                    }
                } else {
                    // Anthropic SSE -> OpenAI SSE
                    let conv = ProxyTranslators.AnthropicToOpenAISSEConverter(requestedModel: requestedModel.isEmpty ? effectiveModel : requestedModel)
                    var lineBuf = Data()
                    for try await byte in bytes {
                        if byte == 0x0A {
                            let line = String(data: lineBuf, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
                            lineBuf.removeAll(keepingCapacity: true)
                            if line.hasPrefix("data:") {
                                let jsonStr = line.dropFirst(5).trimmingCharacters(in: .whitespaces)
                                if !jsonStr.isEmpty, let d = jsonStr.data(using: .utf8) {
                                    for ev in conv.processAnthropicChunk(d) {
                                        writeChunkedData(fd: fd, data: Data(ev.utf8))
                                    }
                                }
                            }
                        } else {
                            lineBuf.append(byte)
                        }
                    }
                    for ev in conv.finish() {
                        writeChunkedData(fd: fd, data: Data(ev.utf8))
                    }
                }
                finishChunkedStream(fd: fd)
                emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: effectiveModel, route: provider.name, status: status, startTime: startTime)
            } else {
                let (data, resp) = try await Self.upstreamSession.data(for: req)
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 502
                if !(200..<300).contains(status) {
                    let errStr = String(data: data, encoding: .utf8) ?? "Upstream HTTP \(status)"
                    if needsCrossTranslation {
                        writeErrorJSON(fd: fd, status: status, message: errStr, isAnthropic: isAnthropic)
                    } else {
                        writeJSONResponse(fd: fd, status: status, body: data)
                    }
                    emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: effectiveModel, route: provider.name, status: status, startTime: startTime, error: "Upstream HTTP \(status)")
                    return
                }
                let outData: Data
                if !needsCrossTranslation {
                    outData = data
                } else if isAnthropic && !upstreamIsAnthropic {
                    outData = ProxyTranslators.openAIResponseToAnthropic(data, requestedModel: requestedModel.isEmpty ? effectiveModel : requestedModel)
                } else {
                    outData = ProxyTranslators.anthropicResponseToOpenAI(data, requestedModel: requestedModel.isEmpty ? effectiveModel : requestedModel)
                }
                writeJSONResponse(fd: fd, status: status, body: outData)
                emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: effectiveModel, route: provider.name, status: status, startTime: startTime)
            }
        } catch {
            writeErrorJSON(fd: fd, status: 502, message: error.localizedDescription, isAnthropic: isAnthropic)
            emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: effectiveModel, route: provider.name, status: 502, startTime: startTime, error: error.localizedDescription)
        }
    }

    private func updateCachedAccount(_ updated: ManagedAccount) {
        lock.lock()
        if let idx = currentAccounts.firstIndex(where: { $0.id == updated.id }) {
            currentAccounts[idx] = updated
        }
        lock.unlock()
    }

    private func emitLog(
        method: String,
        path: String,
        reqModel: String,
        resModel: String,
        route: String,
        status: Int,
        startTime: CFAbsoluteTime,
        error: String? = nil
    ) {
        let ms = Int((CFAbsoluteTimeGetCurrent() - startTime) * 1000)
        onRequestLog?(ProxyRequestLog(
            method: method,
            path: path,
            requestedModel: reqModel,
            resolvedModel: resModel,
            routeLabel: route,
            statusCode: status,
            durationMs: ms,
            error: error
        ))
    }

    private func extractAPIKey(from headers: [String: String]) -> String? {
        if let x = headers["x-api-key"], !x.isEmpty { return x }
        if let auth = headers["authorization"] {
            if auth.lowercased().hasPrefix("bearer ") {
                return String(auth.dropFirst(7)).trimmingCharacters(in: .whitespaces)
            }
            return auth.trimmingCharacters(in: .whitespaces)
        }
        return nil
    }

    // MARK: - Low-Level HTTP Framing

    private func readHTTPRequest(fd: Int32) -> HTTPRequest? {
        var buffer = Data()
        let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n
        var chunk = [UInt8](repeating: 0, count: 16384)
        var headerEndRange: Range<Data.Index>? = nil

        while headerEndRange == nil {
            let n = Darwin.recv(fd, &chunk, chunk.count, 0)
            if n <= 0 { return nil }
            buffer.append(chunk, count: n)
            headerEndRange = buffer.range(of: delimiter)
            if buffer.count > 262_144 { return nil } // 256 KB max headers
        }

        guard let range = headerEndRange else { return nil }
        let headerData = buffer[..<range.lowerBound]
        var bodyData = Data(buffer[range.upperBound...])

        guard let headerStr = String(data: headerData, encoding: .utf8) else { return nil }
        let lines = headerStr.components(separatedBy: "\r\n")
        guard let requestLine = lines.first else { return nil }
        let reqParts = requestLine.split(separator: " ", maxSplits: 2)
        guard reqParts.count >= 2 else { return nil }

        let method = String(reqParts[0]).uppercased()
        let path = String(reqParts[1])
        var headers: [String: String] = [:]
        for line in lines.dropFirst() {
            if let colon = line.firstIndex(of: ":") {
                let k = String(line[..<colon]).trimmingCharacters(in: .whitespaces).lowercased()
                let v = String(line[line.index(after: colon)...]).trimmingCharacters(in: .whitespaces)
                headers[k] = v
            }
        }

        let maxBodyBytes = 32 * 1024 * 1024
        if let te = headers["transfer-encoding"]?.lowercased(), te.contains("chunked") {
            let decoded = readChunkedBody(fd: fd, initial: bodyData, maxBytes: maxBodyBytes)
            return HTTPRequest(method: method, path: path, headers: headers, body: decoded)
        }

        if let clStr = headers["content-length"], let contentLength = Int(clStr), contentLength > 0 {
            guard contentLength <= maxBodyBytes else { return nil }
            while bodyData.count < contentLength {
                let remaining = min(chunk.count, contentLength - bodyData.count)
                let n = Darwin.recv(fd, &chunk, remaining, 0)
                if n <= 0 { break }
                bodyData.append(chunk, count: n)
            }
            if bodyData.count > contentLength {
                bodyData = bodyData.prefix(contentLength)
            }
        }
        return HTTPRequest(method: method, path: path, headers: headers, body: bodyData)
    }

    private func readChunkedBody(fd: Int32, initial: Data, maxBytes: Int) -> Data {
        var raw = initial
        var out = Data()
        var temp = [UInt8](repeating: 0, count: 16384)
        let crlf = Data([0x0D, 0x0A])

        func ensureBytes(_ minCount: Int) -> Bool {
            while raw.count < minCount {
                let n = Darwin.recv(fd, &temp, temp.count, 0)
                if n <= 0 { return false }
                raw.append(temp, count: n)
                if raw.count > maxBytes { return false }
            }
            return true
        }

        while true {
            while raw.range(of: crlf) == nil {
                let n = Darwin.recv(fd, &temp, temp.count, 0)
                if n <= 0 { return out }
                raw.append(temp, count: n)
            }
            guard let lineRange = raw.range(of: crlf) else { break }
            let sizeStr = (String(data: raw[..<lineRange.lowerBound], encoding: .utf8) ?? "")
                .components(separatedBy: ";").first?
                .trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
            raw.removeSubrange(..<lineRange.upperBound)
            guard let chunkSize = Int(sizeStr, radix: 16) else { break }
            if chunkSize == 0 { break }
            guard ensureBytes(chunkSize + 2) else { break }
            out.append(raw.prefix(chunkSize))
            raw.removeFirst(min(raw.count, chunkSize + 2))
            if out.count > maxBytes { break }
        }
        return out
    }

    private func writeJSONResponse(fd: Int32, status: Int, body: Data) {
        writeRawResponse(
            fd: fd,
            status: status,
            statusText: httpStatusText(status),
            headers: [
                "Content-Type": "application/json; charset=utf-8",
                "Access-Control-Allow-Origin": "*"
            ],
            body: body
        )
    }

    private func writeErrorJSON(fd: Int32, status: Int, message: String, isAnthropic: Bool) {
        let obj: [String: Any]
        if isAnthropic {
            obj = [
                "type": "error",
                "error": [
                    "type": status == 429 ? "rate_limit_error" : (status == 401 ? "authentication_error" : "api_error"),
                    "message": message
                ]
            ]
        } else {
            obj = [
                "error": [
                    "message": message,
                    "type": "proxy_error",
                    "code": status
                ]
            ]
        }
        let data = (try? JSONSerialization.data(withJSONObject: obj)) ?? Data("{\"error\":\"\(message)\"}".utf8)
        writeJSONResponse(fd: fd, status: status, body: data)
    }

    private func writeRawResponse(fd: Int32, status: Int, statusText: String, headers: [String: String], body: Data) {
        var head = "HTTP/1.1 \(status) \(statusText)\r\n"
        for (k, v) in headers {
            head += "\(k): \(v)\r\n"
        }
        head += "Content-Length: \(body.count)\r\nConnection: close\r\n\r\n"
        sendAll(fd: fd, data: Data(head.utf8))
        if !body.isEmpty {
            sendAll(fd: fd, data: body)
        }
    }

    private func writeSSEHeaders(fd: Int32) {
        let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\nCache-Control: no-cache\r\nTransfer-Encoding: chunked\r\nAccess-Control-Allow-Origin: *\r\nConnection: close\r\n\r\n"
        sendAll(fd: fd, data: Data(head.utf8))
    }

    private func writeChunkedData(fd: Int32, data: Data) {
        guard !data.isEmpty else { return }
        let hex = String(data.count, radix: 16)
        var frame = Data("\(hex)\r\n".utf8)
        frame.append(data)
        frame.append(Data("\r\n".utf8))
        sendAll(fd: fd, data: frame)
    }

    private func finishChunkedStream(fd: Int32) {
        sendAll(fd: fd, data: Data("0\r\n\r\n".utf8))
    }

    private func sendAll(fd: Int32, data: Data) {
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var total = 0
            while total < data.count {
                let sent = Darwin.send(fd, base.advanced(by: total), data.count - total, 0)
                if sent <= 0 { break }
                total += sent
            }
        }
    }

    private func httpStatusText(_ code: Int) -> String {
        switch code {
        case 200: return "OK"
        case 204: return "No Content"
        case 400: return "Bad Request"
        case 401: return "Unauthorized"
        case 403: return "Forbidden"
        case 404: return "Not Found"
        case 429: return "Too Many Requests"
        case 500: return "Internal Server Error"
        case 502: return "Bad Gateway"
        case 503: return "Service Unavailable"
        default: return "HTTP \(code)"
        }
    }
}
