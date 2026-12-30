import Testing
import Foundation
import Darwin
import SQLite3
@testable import OpenAGCore
@testable import OpenAGManager

@Suite("OpenAGCore Regression & Proxy Tests")
struct OpenAGCoreTests {

    // MARK: - Streaming incident and protocol boundaries

    private func sandbox() throws -> URL {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: false)
        return dir
    }

    private func pool(_ dir: URL, ids: [String] = []) throws -> CodexAuthStore {
        let store = CodexAuthStore(fileURL: dir.appendingPathComponent("auth.json"), homeDirectory: dir)
        for id in ids {
            try store.upsertAccount(auth: .init(accessToken: "fixture-\(id)", refreshToken: "",
                expiresAt: Int64(Date().timeIntervalSince1970) + 3600, accountId: id))
        }
        return store
    }

    private static func sendAll(_ data: Data, to fd: Int32) -> Bool {
        var timeout = timeval(tv_sec: 5, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &timeout, socklen_t(MemoryLayout.size(ofValue: timeout)))
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, 4)
        return data.withUnsafeBytes { bytes in
            var sent = 0
            while sent < bytes.count {
                let n = Darwin.send(fd, bytes.baseAddress!.advanced(by: sent), bytes.count - sent, 0)
                if n < 0 && errno == EINTR { continue }
                guard n > 0 else { return false }
                sent += n
            }
            return true
        }
    }

    private static func respond(_ fd: Int32, _ body: Data, reset: Bool = false, headers: String = "") {
        let length = body.count + (reset ? 100 : 0)
        let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: \(length)\r\n\(headers)Connection: close\r\n\r\n"
        guard sendAll(Data(head.utf8), to: fd), sendAll(body, to: fd), reset else { return }
        // Flush the complete event before aborting the deliberately unfinished HTTP body.
        usleep(40_000)
        var abort = linger(l_onoff: 1, l_linger: 0)
        setsockopt(fd, SOL_SOCKET, SO_LINGER, &abort, socklen_t(MemoryLayout<linger>.size))
    }

    private func startProxy(_ upstream: MockCodexCacheProbeServer, store: CodexAuthStore,
                            logs: LogRecorder = LogRecorder(), custom: ProviderProtocol? = nil,
                            accounts: [ManagedAccount] = []) throws -> LocalProxyServer {
        let url = URL(string: "http://127.0.0.1:\(try upstream.start())")!
        let providers = custom.map { [CustomAPIProvider(id: "fixture", name: "Fixture", protocolKind: $0,
            baseURL: url.absoluteString, defaultModel: "fixture")] } ?? []
        let target = custom != nil ? "fixture" : (accounts.isEmpty ? ProxyConfig.codexTargetId : ProxyConfig.antigravityTargetId)
        let config = ProxyConfig(defaultTargetId: target, antigravityEnabled: !accounts.isEmpty,
                                 codexEnabled: target == ProxyConfig.codexTargetId, providers: providers)
        let proxy = LocalProxyServer(config: config, accounts: accounts, codexStore: store,
                                     codexResponsesURL: url, antigravityEndpoint: url)
        proxy.onRequestLog = { logs.append($0) }
        try proxy.start(port: 0)
        return proxy
    }

    private func post(_ proxy: LocalProxyServer, anthropic: Bool = true, stream: Bool = true,
                      model: String = "gpt-6.3-astra", extra: JSONObject = [:], session: String? = nil) async throws -> (Int, String) {
        let path = anthropic ? "messages" : "chat/completions"
        var request = URLRequest(url: URL(string: "http://127.0.0.1:\(proxy.activePort)/v1/\(path)")!, timeoutInterval: 5)
        request.httpMethod = "POST"
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(session, forHTTPHeaderField: "x-session-id")
        var body = extra
        body["messages"] = [["role": "user", "content": "test"]]
        body["model"] = model
        body["stream"] = stream
        request.httpBody = try JSONSerialization.data(withJSONObject: body)
        let (data, response) = try await URLSession.shared.data(for: request)
        return ((response as? HTTPURLResponse)?.statusCode ?? 0, String(decoding: data, as: UTF8.self))
    }

    private func rawStream(_ proxy: LocalProxyServer, model: String) throws -> Int32 {
        let fd = connectLoopback(port: proxy.activePort)
        guard fd >= 0 else { throw POSIXError(.ECONNREFUSED) }
        let body = #"{"model":"\#(model)","stream":true,"messages":[{"role":"user","content":"test"}]}"#
        let head = "POST /v1/chat/completions HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\n\r\n"
        guard Self.sendAll(Data((head + body).utf8), to: fd) else { Darwin.close(fd); throw POSIXError(.EIO) }
        return fd
    }

    @Test("Codex budgets survive translation with native xhigh, validated precedence and no implicit default")
    func codexBudgets() async throws {
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        let upstream = MockCodexCacheProbeServer()
        defer { upstream.stop() }
        let proxy = try startProxy(upstream, store: pool(dir, ids: ["one"]))
        defer { proxy.stop() }
        let cases: [(Bool, JSONObject, Int?)] = [
            (true, ["max_tokens": 32768, "output_config": ["effort": "xhigh"]], 32768),
            (false, ["max_completion_tokens": 8192], 8192), (false, ["max_tokens": 4096], 4096),
            (false, ["max_tokens": 4096, "max_completion_tokens": 8192], 8192),
            (false, ["max_tokens": 512, "max_completion_tokens": false], 512),
            (true, ["max_tokens": 1], 16), (false, ["max_completion_tokens": 15], 16),
            (true, [:], nil), (false, [:], nil)
        ]
        for (anthropic, extra, expected) in cases {
            let response = try await post(proxy, anthropic: anthropic, stream: false, extra: extra)
            #expect(response.0 == 200)
            let body = try jsonObject(#require(upstream.capturedRequests.last).body)
            #expect(body["max_output_tokens"] as? Int == expected)
            if expected == nil { #expect(body["max_output_tokens"] == nil) }
            if expected == 32768 { #expect((body["reasoning"] as? JSONObject)?["effort"] as? String == "xhigh") }
        }
        for bad in [0, -1, true, false, NSNull(), 12.5, "32"] as [Any] {
            let a = CodexTranslators.anthropicToCodexResponses(["max_tokens": bad], resolvedModel: "gpt-6.3-astra")
            let o = CodexTranslators.openAIToCodexResponses(["max_completion_tokens": bad, "max_tokens": bad], resolvedModel: "gpt-6.3-astra")
            #expect(a["max_output_tokens"] == nil && o["max_output_tokens"] == nil)
        }
    }

    @Test("Mixed SSE newlines and multiline events survive every byte boundary")
    func mixedSSE() throws {
        var parser = LocalProxyServer.SSEParser()
        var results = [String]()
        for byte in ": comment\r\nevent: test\ndata: {\r\ndata:  \"text\":\"π\"}\n\rdata: last\r\rdata: [DONE]".utf8 {
            var cursor = 0
            if let payload = try parser.next(in: Data([byte]), cursor: &cursor) { results.append(String(decoding: payload, as: UTF8.self)) }
        }
        let last = try parser.finish()
        results.append(String(decoding: try #require(last), as: UTF8.self))
        #expect(results == ["{\n \"text\":\"π\"}", "last", "[DONE]"])
    }

    @Test("Codex terminal events win over transport reset in both protocols and delivery modes")
    func terminalBeforeReset() async throws {
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        let logs = LogRecorder()
        let upstream = MockCodexCacheProbeServer { fd, index in
            let type = index <= 4 ? "completed" : "incomplete"
            let delta = "data: {\"type\":\"response.output_text.delta\",\r\ndata: \"delta\":\"answer\"}\n\n"
            let end = #"data: {"type":"response.\#(type)","response":{"status":"\#(type)","incomplete_details":{"reason":"max_output_tokens"},"usage":{"output_tokens":8}}}"#
            Self.respond(fd, Data((delta + end + "\r\n\r\n").utf8), reset: true)
        }
        defer { upstream.stop() }
        let proxy = try startProxy(upstream, store: pool(dir, ids: ["a", "b"]), logs: logs)
        defer { proxy.stop() }
        for incomplete in [false, true] {
            for anthropic in [true, false] {
                for stream in [true, false] {
                    let (status, body) = try await post(proxy, anthropic: anthropic, stream: stream)
                    let finish = incomplete ? (anthropic ? "max_tokens" : "length") : (anthropic ? "end_turn" : "stop")
                    #expect(status == 200 && body.contains("answer") && body.contains("\"\(finish)\""))
                    #expect(!body.contains("interrupted"))
                }
            }
        }
        #expect(upstream.capturedRequests.count == 8)
        let entries = await logs.waitForEntries(8)
        #expect(entries.map(\.statusCode) == Array(repeating: 200, count: 8))
    }

    @Test("Interrupted Codex generation retains TTFT, measured usage, passive quota and concurrent cooldown; no replay")
    func codexInterrupted() async throws {
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try pool(dir, ids: ["a", "b"])
        let logs = LogRecorder()
        let now = Int64(Date().timeIntervalSince1970)
        let upstream = MockCodexCacheProbeServer { fd, index in
            if index == 2 {
                for id in ["a", "b"] { store.recordRateLimit(accountId: id, resetAt: now + 600, error: "limit", now: now) }
            }
            let data = #"data: {"type":"response.output_text.delta","delta":"partial","response":{"usage":{"input_tokens":45,"output_tokens":7,"input_tokens_details":{"cached_tokens":12}}}}"#
            Self.respond(fd, Data((data + "\n\n").utf8), reset: true,
                         headers: "x-codex-secondary-used-percent: \(index * 17)\r\nx-codex-secondary-reset-after-seconds: 3600\r\n")
        }
        defer { upstream.stop() }
        let proxy = try startProxy(upstream, store: store, logs: logs)
        defer { proxy.stop() }
        let buffered = try await post(proxy, stream: false)
        #expect(buffered.0 == 502)
        #expect(upstream.capturedRequests.count == 1)
        let streamed = try await post(proxy)
        #expect(streamed.0 == 200 && streamed.1.contains("partial") && streamed.1.contains("interrupted"))
        #expect(!streamed.1.contains("end_turn"))
        #expect(upstream.capturedRequests.count == 2)
        let entries = await logs.waitForEntries(2)
        let log = try #require(entries.last)
        #expect(entries.count == 2 && entries.first?.statusCode == 502)
        #expect(log.statusCode == 502 && log.isStream == true && log.ttftMs != nil)
        #expect(log.inputTokens == 45 && log.outputTokens == 7 && log.cacheReadTokens == 12)
        let id = try #require(upstream.capturedRequests.last?.account)
        let account = try #require(store.loadAccounts().first { $0.id == id })
        #expect(account.quota?.secondaryUsedPercent == 34)
        #expect(account.cooldownUntil == now + 600 && account.lastError == "limit")
    }

    @Test("Usage-limit SSE preserves the provider reset, and malformed terminal envelopes cannot signal success")
    func codexFailureReset() async throws {
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        let reset = Int64(Date().timeIntervalSince1970) + 3600
        let store = try pool(dir, ids: ["a"])
        let upstream = MockCodexCacheProbeServer { fd, _ in
            let event = #"data: {"type":"response.failed","response":{"error":{"code":"usage_limit_reached","message":"limit","resets_at":\#(reset)}}}"#
            Self.respond(fd, Data((event + "\n\n").utf8), headers: "Retry-After: 30\r\n")
        }
        defer { upstream.stop() }
        let logs = LogRecorder()
        let proxy = try startProxy(upstream, store: store, logs: logs)
        defer { proxy.stop() }
        for stream in [true, false] {
            let response = try await post(proxy, anthropic: !stream, stream: stream)
            #expect(response.0 == (stream ? 200 : 429))
            #expect(response.1.contains("limit"))
            #expect(store.loadAccounts().first?.cooldownUntil == reset)
        }
        let entries = await logs.waitForEntries(2)
        #expect(entries.map(\.statusCode) == [429, 429])
        for bad in [#"{"type":"response.completed"}"#, #"{"type":"response.completed","response":{"status":"failed"}}"#,
                    #"{"type":"response.incomplete","response":{},"error":{"message":"failed"}}"#] {
            let agg = CodexTranslators.CodexResponseAggregator()
            agg.processEvent(Data(bad.utf8))
            #expect(!agg.sawTerminal)
        }
    }

    @Test("A closed downstream cancels a silent upstream before headers, not just on the next delta")
    func silentDisconnect() throws {
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        let closed = DispatchSemaphore(value: 0)
        let upstream = MockCodexCacheProbeServer { fd, _ in
            var timeout = timeval(tv_sec: 4, tv_usec: 0)
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &timeout, socklen_t(MemoryLayout<timeval>.size))
            var byte: UInt8 = 0
            let received = Darwin.recv(fd, &byte, 1, 0)
            if received == 0 || (received < 0 && errno == ECONNRESET) { closed.signal() }
        }
        defer { upstream.stop() }
        let proxy = try startProxy(upstream, store: pool(dir, ids: ["a"]))
        defer { proxy.stop() }
        let fd = try rawStream(proxy, model: "gpt-6.3-astra")
        for _ in 0..<200 where upstream.capturedRequests.isEmpty { usleep(5_000) }
        Darwin.close(fd)
        #expect(upstream.capturedRequests.count == 1)
        #expect(closed.wait(timeout: .now() + 2.5) == .success)
    }

    @Test("Half-closing the request does not cancel a proxied response or lose its final event")
    func halfClosedDownstream() throws {
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        let upstream = MockCodexCacheProbeServer { fd, _ in
            let event = #"data: {"type":"response.completed","response":{"status":"completed"}}"#
            Self.respond(fd, Data((event + "\r\n\r\n").utf8))
        }
        defer { upstream.stop() }
        let proxy = try startProxy(upstream, store: pool(dir, ids: ["a"]))
        defer { proxy.stop() }
        for _ in 0..<8 {
            let fd = try rawStream(proxy, model: "gpt-6.3-astra")
            defer { Darwin.close(fd) }
            try #require(Darwin.shutdown(fd, SHUT_WR) == 0)
            var bytes = Data(), buf = [UInt8](repeating: 0, count: 4096)
            while true {
                let n = Darwin.recv(fd, &buf, buf.count, 0)
                if n < 0 && errno == EINTR { continue }
                if n <= 0 { break }
                bytes.append(buf, count: n)
            }
            let response = String(decoding: bytes, as: UTF8.self)
            #expect(response.contains("200 OK") && response.contains("[DONE]") && response.hasSuffix("0\r\n\r\n"))
        }
        #expect(upstream.capturedRequests.count == 8)
    }

    @Test("Slow TCP reader gets every byte and event after crossing the upstream high water mark")
    func slowDownstream() throws {
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        let padding = String(repeating: "z", count: 16_384)
        let body = Data(((0..<384).map { "data: {\"seq\":\($0),\"text\":\"\(padding)\"}\n\n" }.joined() + "data: [DONE]\n\n").utf8)
        let upstream = MockCodexCacheProbeServer { fd, _ in Self.respond(fd, body) }
        defer { upstream.stop() }
        let proxy = try startProxy(upstream, store: pool(dir), custom: .openai)
        defer { proxy.stop() }
        let fd = try rawStream(proxy, model: "fixture")
        defer { Darwin.close(fd) }
        var wire = Data(), buf = [UInt8](repeating: 0, count: 32_768)
        while true {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            wire.append(buf, count: n)
            usleep(1_000)
        }
        let header = try #require(wire.range(of: Data("\r\n\r\n".utf8)))
        var cursor = header.upperBound
        var decoded = Data()
        while true {
            let line = try #require(wire[cursor...].range(of: Data([13, 10])))
            let size = try #require(Int(String(decoding: wire[cursor..<line.lowerBound], as: UTF8.self), radix: 16))
            cursor = line.upperBound
            try #require(size >= 0 && size <= wire.count - cursor - 2)
            if size == 0 { break }
            decoded.append(wire[cursor..<(cursor + size)])
            cursor += size + 2
        }
        #expect(decoded == body)
        #expect(upstream.capturedRequests.count == 1)
    }

    @Test("Clean EOF cannot manufacture a successful cross-protocol or Antigravity stop")
    func truncatedTranslations() async throws {
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        let cases: [(ProviderProtocol?, Bool, String)] = [
            (.openai, true, #"{"choices":[{"delta":{"content":"partial"},"finish_reason":null}]}"#),
            (.anthropic, false, #"{"type":"content_block_delta","index":0,"delta":{"type":"text_delta","text":"partial"}}"#),
            (nil, true, #"{"response":{"candidates":[{"content":{"parts":[{"text":"partial"}]}}]}}"#),
            (nil, false, #"{"candidates":[{"content":{"parts":[{"text":"partial"}]}}]}"#)
        ]
        for (kind, anthropic, json) in cases {
            let upstream = MockCodexCacheProbeServer { fd, _ in Self.respond(fd, Data("data: \(json)\n\n".utf8)) }
            defer { upstream.stop() }
            let logs = LogRecorder()
            let model = kind == nil ? "gemini-4-hydrogen" : "fixture"
            let account = ManagedAccount(email: "alice@example.com", token: .init(accessToken: "fixture", refreshToken: "local",
                expiryTimestamp: Int64(Date().timeIntervalSince1970) + 3600), quota: .init(models: [.init(name: model, percentage: 80)]))
            let proxy = try startProxy(upstream, store: pool(dir), logs: logs, custom: kind, accounts: kind == nil ? [account] : [])
            defer { proxy.stop() }
            let response = try await post(proxy, anthropic: anthropic, model: model)
            #expect(response.1.contains("partial") && response.1.contains("interrupted"))
            #expect(!response.1.contains("end_turn") && !response.1.contains("\"stop\""))
            let entries = await logs.waitForEntries(1)
            #expect(entries.last?.statusCode == 502)
        }
    }

    @Test("Output-limited incomplete function calls never become empty tool invocations")
    func truncatedTools() throws {
        for suffix in ["", #"{"type":"response.function_call_arguments.delta","item_id":"fc","delta":"{\"x\":"}"#,
                       #"{"type":"response.output_item.done","item":{"id":"fc","type":"function_call","status":"incomplete","arguments":""}}"#] {
            let a = CodexTranslators.CodexToAnthropicSSEConverter(requestedModel: "gpt-6.3-astra")
            let o = CodexTranslators.CodexToOpenAISSEConverter(requestedModel: "gpt-6.3-astra")
            let agg = CodexTranslators.CodexResponseAggregator()
            var chunks = [String]()
            for event in [#"{"type":"response.output_item.added","item":{"type":"function_call","id":"fc","call_id":"call","name":"read"}}"#, suffix,
                          #"{"type":"response.incomplete","response":{"incomplete_details":{"reason":"max_output_tokens"}}}"#] where !event.isEmpty {
                let data = Data(event.utf8)
                agg.processEvent(data)
                chunks += a.processEvent(data) + o.processEvent(data)
            }
            chunks += a.finish() + o.finish()
            let buffered = agg.buildAnthropicJSON(requestedModel: "test") + agg.buildOpenAIJSON(requestedModel: "test")
            for output in [chunks.joined(), String(decoding: buffered, as: UTF8.self)] {
                #expect(output.contains("max_tokens") && output.contains("length"))
                #expect(!output.contains("tool_use") && !output.contains("tool_calls"))
            }
        }
    }

    @Test("Conversation identity and server turn state stay separate with a shared explicit cache key")
    func sharedCacheSessions() async throws {
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        let upstream = MockCodexCacheProbeServer()
        defer { upstream.stop() }
        let proxy = try startProxy(upstream, store: pool(dir, ids: ["one"]))
        defer { proxy.stop() }
        let extra = ["prompt_cache_key": "shared"]
        let keys = ["A", "B"].map { CodexTranslators.conversationKey(from: extra, headers: ["x-session-id": $0], resolvedModel: "gpt-6.3-astra") }
        #expect(keys[0] != keys[1])
        for session in ["A", "B", "A", "B"] {
            let result = try await post(proxy, stream: false, extra: extra, session: session)
            #expect(result.0 == 200)
        }
        #expect(upstream.capturedRequests.allSatisfy { $0.promptCacheKey == "shared" })
        #expect(upstream.capturedRequests.map(\.turnState) == ["", "", "sticky-turn-token-v1", "sticky-turn-token-v2"])
    }

    // MARK: - Routing, configuration and identity isolation

    @Test("Proxy authentication fails closed and checked load distinguishes missing from damaged configuration")
    func checkedProxyConfig() throws {
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = ProxyConfigStore(fileURL: dir.appendingPathComponent("proxy.json"))
        let initial = try store.loadChecked()
        #expect(!initial.autoStart && !FileManager.default.fileExists(atPath: store.fileURL.path))
        for key in ["", " \t\n", "sk-openag-local", " sk-openag-local "] {
            let config = ProxyConfig(apiKey: key, requireAuth: true)
            #expect(throws: Error.self) { try config.validate() }
            #expect(throws: Error.self) { try store.save(config) }
        }
        try Data("{".utf8).write(to: store.fileURL)
        #expect(throws: DecodingError.self) { try store.loadChecked() }
        let proxy = LocalProxyServer(config: .init(apiKey: "", requireAuth: true), codexStore: try pool(dir))
        try proxy.start(port: 0)
        defer { proxy.stop() }
        for header in ["", "Authorization: Bearer sk-openag-local\r\n"] {
            let request = "GET /v1/models HTTP/1.1\r\nHost: localhost\r\n\(header)\r\n"
            let data = sendRawTCP(port: proxy.activePort, payload: Data(request.utf8), halfCloseWrite: false)
            #expect(String(decoding: data, as: UTF8.self).hasPrefix("HTTP/1.1 401"))
        }
    }

    @Test("Concurrent Gemini conversations can reuse a tool ID without mixing thought signatures")
    func thoughtNamespaces() throws {
        let call = UUID().uuidString
        DispatchQueue.concurrentPerform(iterations: 16) { i in
            let json = #"{"candidates":[{"content":{"parts":[{"functionCall":{"id":"\#(call)","name":"read","args":{}},"thoughtSignature":"sig-\#(i)"}]},"finishReason":"STOP"}]}"#
            _ = ProxyTranslators.antigravityToAnthropicResponse(Data(json.utf8), requestedModel: "gemini-4-neon", namespace: "conversation-\(i)")
        }
        for i in 0..<16 {
            let namespace = "conversation-\(i)"
            #expect(ProxyTranslators.lookupThoughtSignature(for: call, namespace: namespace) == "sig-\(i)")
            let block = ["type": "tool_use", "name": "read", "id": call]
            let body: JSONObject = ["messages": [["role": "assistant", "content": [block]]]]
            let translated = ProxyTranslators.anthropicToAntigravity(body: body, resolvedModel: "gemini-4-neon", projectId: nil, namespace: namespace)
            let request = try #require(translated["request"] as? JSONObject)
            let content = try #require((request["contents"] as? [JSONObject])?.first)
            #expect((content["parts"] as? [JSONObject])?.first?["thoughtSignature"] as? String == "sig-\(i)")
        }
        #expect(ProxyTranslators.lookupThoughtSignature(for: call) == nil)
    }

    @Test("Gemini limits both deep and broad reference expansion; Argon routes to its canonical ID")
    func geminiSchemaBudgets() throws {
        #expect(ProxyTranslators.resolveAntigravityModel("orchestrator-argon") == "gemini-pro-orchestrator-argon")
        func translate(depth: Int, branching: Bool) throws {
            var defs: JSONObject = ["n0": ["type": "string"]]
            for i in 1...depth {
                let ref = ["$ref": "#/$defs/n\(i - 1)"]
                if branching { defs["n\(i)"] = ["type": "object", "properties": ["left": ref, "right": ref]] as JSONObject }
                else { defs["n\(i)"] = ref }
            }
            let schema: JSONObject = ["$defs": defs, "$ref": "#/$defs/n\(depth)"]
            let tool: JSONObject = ["name": "read", "input_schema": schema]
            _ = try ProxyTranslators.checkedAntigravityRequest(body: ["tools": [tool]], isAnthropic: true,
                resolvedModel: "gemini-4-neon", projectId: nil, namespace: "budget")
        }
        try translate(depth: 3, branching: true)
        #expect(throws: URLError(.dataLengthExceedsMaximum)) { try translate(depth: 60, branching: false) }
        #expect(throws: URLError(.dataLengthExceedsMaximum)) { try translate(depth: 14, branching: true) }
        var nested: JSONObject = ["type": "string"]
        for _ in 0..<50 { nested = ["anyOf": [nested]] }
        let fallback = try #require(ProxyTranslators.sanitizeSchemaForGemini(nested) as? JSONObject)
        #expect(fallback["type"] as? String == "object")
        let huge: JSONObject = ["description": String(repeating: "z", count: 4 * 1024 * 1024 + 1)]
        let tool: JSONObject = ["type": "function", "function": ["name": "read", "parameters": huge] as JSONObject]
        #expect(throws: URLError(.dataLengthExceedsMaximum)) {
            try ProxyTranslators.checkedAntigravityRequest(body: ["tools": [tool]], isAnthropic: false,
                resolvedModel: "gemini-4-neon", projectId: nil, namespace: "budget")
        }
    }

    @Test("Claude provider-switch scripts restore exact bytes and mode per link lifecycle and reject damaged backups")
    func providerSwitchCycles() throws {
        let home = try sandbox()
        defer { try? FileManager.default.removeItem(at: home) }
        let script = home.appendingPathComponent(".claude/provider-switch/env.sh")
        let settings = home.appendingPathComponent(".claude/settings.json")
        try FileManager.default.createDirectory(at: script.deletingLastPathComponent(), withIntermediateDirectories: true)
        let backups = [script, settings].map { $0.deletingPathExtension().appendingPathExtension("openag.bak") }
        for cycle in 1...2 {
            let bytes = Data("#!/bin/sh\r\n# original \(cycle)\r\nexport CUSTOM=yes".utf8)
            let mode = cycle == 1 ? 0o750 : 0o640
            try bytes.write(to: script)
            try FileManager.default.setAttributes([.posixPermissions: mode], ofItemAtPath: script.path)
            try Data("{\"model\":\"before-\(cycle)\"}".utf8).write(to: settings)
            for model in ["first", "second"] {
                try ClientConfigHelper.applyToClaudeCode(baseURL: "http://127.0.0.1:8317", apiKey: "test", model: model, homeDirectory: home)
            }
            let managed = try Data(contentsOf: script), active = try Data(contentsOf: settings)
            #expect(managed != bytes)
            for backup in backups {
                let snapshot = try Data(contentsOf: backup)
                try Data("{".utf8).write(to: backup)
                #expect(throws: Error.self) { try ClientConfigHelper.resetClaudeCodeToPro(homeDirectory: home) }
                #expect(try Data(contentsOf: script) == managed)
                #expect(try Data(contentsOf: settings) == active)
                try snapshot.write(to: backup)
            }
            try ClientConfigHelper.resetClaudeCodeToPro(homeDirectory: home)
            #expect(try Data(contentsOf: script) == bytes)
            let attrs = try FileManager.default.attributesOfItem(atPath: script.path)
            #expect(attrs[.posixPermissions] as? Int == mode)
            #expect(try jsonObject(Data(contentsOf: settings))["model"] as? String == "before-\(cycle)")
            #expect(backups.allSatisfy { !FileManager.default.fileExists(atPath: $0.path) })
        }
    }

    @Test("Background catalog updates relink OpenCode and Pi without selecting them as default")
    func preserveExternalDefault() throws {
        let home = try sandbox()
        defer { try? FileManager.default.removeItem(at: home) }
        let open = home.appendingPathComponent(".config/opencode/opencode.json")
        let pi = home.appendingPathComponent(".pi/agent/settings.json")
        func sync(_ port: Int, preserve: Bool) throws {
            let base = "http://127.0.0.1:\(port)"
            try ClientConfigHelper.applyToOpenCode(baseURL: base, apiKey: "fixture", defaultModel: "new", models: [], preserveExternalDefault: preserve, homeDirectory: home)
            try ClientConfigHelper.applyToPi(baseURL: base, apiKey: "fixture", defaultModel: "new", models: [], preserveExternalDefault: preserve, homeDirectory: home)
        }
        try sync(8317, preserve: false)
        var root = try jsonObject(Data(contentsOf: open))
        root["model"] = "external/chosen"
        try JSONSerialization.data(withJSONObject: root).write(to: open)
        let settings = Data(#"{"defaultProvider":"external","defaultModel":"chosen"}"#.utf8)
        try settings.write(to: pi)
        try sync(8371, preserve: true)
        #expect(try jsonObject(Data(contentsOf: open))["model"] as? String == "external/chosen")
        #expect(try Data(contentsOf: pi) == settings)
        #expect(ClientConfigHelper.isOpenCodeConfiguredForProxy(port: 8371, homeDirectory: home))
        #expect(ClientConfigHelper.isPiConfiguredForProxy(port: 8371, homeDirectory: home))
    }

    @Test("Codex fractional display rounding is not a block; usage windows retain separate observation times")
    func independentCodexWindows() throws {
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try pool(dir, ids: ["a"])
        let json = #"{"rate_limit":{"allowed":true,"limit_reached":false,"primary_window":{"used_percent":99.7,"reset_at":5000}}}"#
        let wham = try #require(CodexAuthStore.parseWhamUsageJSON(Data(json.utf8), now: 100))
        let passive = try #require(CodexAuthStore.parseRateLimitHeaders(["x-codex-secondary-used-percent": "99.7"], existing: nil, now: 101))
        for q in [wham.quota, passive] {
            store.updateQuota(accountId: "a", quota: q, now: 110)
            let account = try #require(store.loadAccounts().first)
            #expect(account.isHealthyForUse(now: 110))
            #expect(account.effectiveRemainingPercent(now: 110) == 1)
            #expect(account.cooldownUntil == nil)
        }
        for q in [CodexQuotaSnapshot(primaryUsedPercent: 12, primaryResetAt: 6000, lastUpdated: 120),
                  .init(secondaryUsedPercent: 45, secondaryResetAt: 9000, lastUpdated: 150),
                  .init(primaryUsedPercent: 22, primaryResetAt: 6000, lastUpdated: 140),
                  .init(primaryUsedPercent: 88, secondaryUsedPercent: 77, lastUpdated: 130)] {
            store.updateQuota(accountId: "a", quota: q, now: 160)
        }
        let q = try #require(store.loadAccounts().first?.quota)
        #expect(q.primaryUsedPercent == 22 && q.primaryResetAt == 6000)
        #expect(q.secondaryUsedPercent == 45 && q.secondaryResetAt == 9000 && q.lastUpdated == 150)
        store.updateQuota(accountId: "a", quota: .init(primaryUsedPercent: 100, primaryResetAt: 6000, lastUpdated: 161), now: 161)
        #expect(store.loadAccounts().first?.isHealthyForUse(now: 162) == false)
    }

    @Test("Unobserved quota windows stay idle across partial updates, including persisted extreme percentages")
    func idleCodexWindows() throws {
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try pool(dir, ids: ["a"])
        let fresh = CodexQuotaSnapshot(primaryUsedPercent: 0, primaryResetAt: 18100, secondaryUsedPercent: 0,
                                       secondaryResetAt: 604900, lastUpdated: 100)
        store.updateQuota(accountId: "a", quota: fresh, now: 100)
        store.updateQuota(accountId: "a", quota: .init(planType: "plus", lastUpdated: 1200), now: 1200)
        let q = try #require(store.loadAccounts().first?.quota)
        #expect(q.activePrimaryResetAt(now: 1200) == nil && q.activeSecondaryResetAt(now: 1200) == nil)
        let bad = CodexQuotaSnapshot(primaryUsedPercent: Int.min, secondaryUsedPercent: Int.min, lastUpdated: Int64.min)
        #expect(bad.primaryRemainingPercent() == 100 && bad.secondaryRemainingPercent() == 100)
        #expect(!CodexQuotaSnapshot(limitReached: true, lastUpdated: Int64.min).isExhausted(now: 1200))
    }

    @Test("A revoked paid account neither receives discovery nor blocks caching the free catalog")
    func revokedPaidDiscovery() async throws {
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = try pool(dir, ids: ["paid", "free"])
        store.updateQuota(accountId: "paid", quota: .init(planType: "plus"))
        store.updateQuota(accountId: "free", quota: .init(planType: "free"))
        store.recordAuthError(accountId: "paid", error: "invalid_grant")
        let upstream = MockCodexCacheProbeServer { fd, _ in
            Self.respond(fd, Data(#"{"models":[{"slug":"gpt-6.3-astra","visibility":"list","supported_in_api":true}]}"#.utf8))
        }
        defer { upstream.stop() }
        let models = try await store.fetchAvailableModels(endpoint: URL(string: "http://127.0.0.1:\(try upstream.start())/models")!)
        #expect(upstream.capturedRequests.compactMap(\.account) == ["free"])
        #expect(models.map(\.id) == ["gpt-6.3-astra"])
        #expect(store.loadCachedModels().map(\.id) == models.map(\.id))
    }

    @Test("Same-email vault records cannot cross account IDs or be removed together")
    func vaultAccountScope() throws {
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        let vault = CodexVaultStore(fileURL: dir.appendingPathComponent("vault.json"))
        let email = "alice@example.com"
        for id in ["first", "second"] {
            try vault.upsert(.init(email: email, password: "fixture-\(id)", accountId: id))
        }
        #expect(vault.credential(forEmail: email) == nil)
        #expect(vault.credential(forAccountId: "third", email: email) == nil)
        #expect(vault.credential(forAccountId: "first", email: email)?.password == "fixture-first")
        try vault.remove(accountId: "first")
        #expect(vault.credential(forAccountId: "first", email: email) == nil)
        #expect(vault.credential(forAccountId: "second")?.password == "fixture-second")
    }

    // MARK: - Accounts, quota and local credentials

    private func fixtureAccount() -> ManagedAccount {
        ManagedAccount(id: "alice", email: "alice@example.com", token: .init(accessToken: "old", refreshToken: "r1", expiryTimestamp: 900),
                       quota: .init(models: [.init(name: "gemini-4-neon", percentage: 80)], lastUpdated: 100))
    }

    @Test("Credential CAS accepts rotated refresh and shorter-lived forced tokens but rejects stale results")
    func checkedCredentialCAS() throws {
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AccountStore(fileURL: dir.appendingPathComponent("accounts.json"))
        let account = fixtureAccount()
        try store.upsert(account)
        let rotated = OAuthTokenData(accessToken: "rotated", refreshToken: "r2", expiryTimestamp: 800)
        let commit = try store.updateTokenChecked(accountId: account.id, email: account.email, token: rotated, expectedRefreshToken: "r1")
        #expect(commit.committedTokenIDs == [account.id])
        #expect(commit.database.accounts.first?.token == rotated)
        let stale = try store.updateTokenChecked(accountId: account.id, email: account.email, token: account.token, expectedRefreshToken: "r1")
        #expect(stale.conflictedIDs == [account.id])
        var forced = account
        forced.token = .init(accessToken: "replacement", refreshToken: "r2", expiryTimestamp: 700)
        let accepted = try store.mergeExistingChecked([forced], expectedRefreshTokens: [account.id: "r2"], expectedAccessTokens: [account.id: "rotated"])
        #expect(accepted.committedTokenIDs == [account.id])
        let conflict = try store.updateTokenChecked(accountId: account.id, email: account.email, token: rotated,
                                                   expectedRefreshToken: "r2", expectedAccessToken: "rotated")
        #expect(conflict.conflictedIDs == [account.id])
        #expect(try store.loadChecked().accounts.first?.token == forced.token)
    }

    @Test("A credential replaced mid-refresh cannot be published, returned or restored from a stale proxy task")
    func reimportDuringRefresh() async throws {
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        let account = fixtureAccount()
        var replacement = account
        replacement.token = .init(accessToken: "new", refreshToken: "r2", expiryTimestamp: Int64(Date().timeIntervalSince1970) + 3600)
        let started = AsyncStream<Void>.makeStream(), resume = AsyncStream<Void>.makeStream()
        let proxy = LocalProxyServer(config: .init(), accounts: [account], codexStore: try pool(dir), antigravityEndpoint: nil) { _ in
            started.continuation.yield(())
            for await _ in resume.stream { break }
            return OAuthTokenData(accessToken: "stale", refreshToken: "r1")
        }
        proxy.onAccountTokenRefreshedWithExpected = { _, _, _ in Issue.record("Published obsolete refresh") }
        let task = Task { try await proxy.refreshGoogleAccountToken(account, force: true) }
        for await _ in started.stream { break }
        proxy.updateAccounts([replacement])
        resume.continuation.finish()
        do { _ = try await task.value; Issue.record("Returned obsolete credential") } catch is CancellationError {}
        let current = try await proxy.refreshGoogleAccountToken(replacement, force: false)
        #expect(current.token == replacement.token)
    }

    @Test("Google forced refresh publishes the original CAS pair once and refuses a reassigned identity")
    func googleRefreshCallback() async throws {
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        let account = fixtureAccount()
        let store = AccountStore(fileURL: dir.appendingPathComponent("accounts.json"))
        try store.upsert(account)
        let token = OAuthTokenData(accessToken: "forced", refreshToken: "r2", expiryTimestamp: Int64(Date().timeIntervalSince1970) + 3600)
        let proxy = LocalProxyServer(config: .init(), accounts: [account], codexStore: try pool(dir), antigravityEndpoint: nil) { _ in token }
        proxy.onAccountTokenRefreshedWithExpected = { updated, original, rejected in
            #expect(original == "r1" && rejected == "old")
            do {
                let result = try store.updateTokenChecked(accountId: updated.id, email: updated.email, token: updated.token,
                                                          expectedRefreshToken: original, expectedAccessToken: rejected)
                #expect(result.committedTokenIDs == [updated.id])
            } catch { Issue.record(error) }
        }
        let current = try await proxy.refreshGoogleAccountToken(account, force: true)
        #expect(try store.loadChecked().accounts.first?.token == token)
        var other = current
        other.email = "other@example.com"
        proxy.updateAccounts([other])
        do { _ = try await proxy.refreshGoogleAccountToken(current, force: false); Issue.record("Cross-identity token reuse") }
        catch is CancellationError {}
    }

    @Test("New auth errors survive late successes, stale errors and equal quota timestamps")
    func authResultOrdering() throws {
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AccountStore(fileURL: dir.appendingPathComponent("accounts.json"))
        let account = fixtureAccount()
        try store.upsert(account)
        var failure = account
        failure.lastError = "invalid_grant"
        failure.authResultAt = 300
        failure.lastErrorAt = 300
        try store.mergeExisting([failure])
        var late = account
        late.authResultAt = 200
        try store.mergeExisting([late])
        late.lastError = "old error"
        late.lastErrorAt = 200
        let after = try #require(try store.mergeExisting([late]).accounts.first)
        #expect(after.lastError == failure.lastError && after.lastErrorAt == 300 && after.authResultAt == 300)
        var recovered = account
        recovered.authResultAt = 400
        try store.mergeExisting([recovered])
        let final = try #require(try store.mergeExisting([failure]).accounts.first)
        #expect(final.authResultAt == 400 && final.lastError == nil && final.lastErrorAt == nil)
    }

    @Test("Identity mismatches, control characters and duplicate persisted IDs fail without credential replacement")
    func accountIdentityValidation() async throws {
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("accounts.json")
        let store = AccountStore(fileURL: file)
        let account = fixtureAccount()
        try store.upsert(account)
        let original = try Data(contentsOf: file)
        let entry = AccountStore.ParsedImportEntry(email: account.email, name: nil, refreshToken: "other")
        do {
            _ = try await store.importValidatedNamedEntries([entry]) { _ in
                (.init(accessToken: "different", refreshToken: "other"), "bob@example.com")
            }
            Issue.record("Accepted mismatched Google identity")
        } catch AccountStore.ImportError.identityMismatch {}
        for character in ["\u{1B}", "\n", "\u{7f}"] {
            var bad = account
            bad.email = "a\(character)lice@example.com"
            #expect(throws: Error.self) { try store.upsert(bad) }
            let raw = try JSONSerialization.data(withJSONObject: [["email": bad.email, "refresh_token": "fixture"]])
            #expect(AccountStore.parseImportEntries(from: raw).isEmpty)
        }
        let duplicate = AccountsDatabase(accounts: [account, account])
        #expect(throws: Error.self) { try store.save(duplicate) }
        #expect(try Data(contentsOf: file) == original)
        try JSONEncoder().encode(duplicate).write(to: file)
        #expect(throws: DecodingError.self) { try store.loadChecked() }
    }

    @Test("Family variants recover independently; persisted percentages clamp before ranking")
    func modelRecovery() throws {
        let raw = #"{"models":{"gemini-4-neon-high":{"displayName":"Neon (High)","quotaInfo":{"remainingFraction":0,"resetTime":"2030-01-01T01:00:00Z"}},"gemini-4-neon-low":{"displayName":"Neon (Low)","quotaInfo":{"remainingFraction":0.4,"resetTime":"2030-01-01T03:00:00Z"}}}}"#
        let parsed = try #require(GoogleAPIClient.parseModelCatalog(Data(raw.utf8))?.first)
        let quota = try JSONDecoder().decode(ModelQuota.self, from: JSONEncoder().encode(parsed))
        let start = try #require(QuotaFormatting.parseISO8601("2030-01-01T00:00:00Z"))
        #expect(quota.effectivePercentage(now: start) == 0)
        #expect(quota.effectivePercentage(now: start.addingTimeInterval(3601)) == 40)
        #expect(quota.effectivePercentage(now: start.addingTimeInterval(10801)) == 100)
        for (invalid, expected) in [(Int.max, 100), (-30, 0)] {
            let json = Data("{\"name\":\"gemini-4-neon\",\"percentage\":\(invalid)}".utf8)
            let decoded = try JSONDecoder().decode(ModelQuota.self, from: json)
            #expect(decoded.percentage == expected && decoded.effectivePercentage() == expected)
        }
    }

    @Test("Orchestrator selection respects underlying family, depletion and refresh provenance")
    func quotaProvenance() {
        let id = UUID(), model = "gemini-pro-orchestrator-neon"
        var a = fixtureAccount()
        a.quota = .init(models: [.init(name: "gemini-4-neon", percentage: 0), .init(name: "gemini-4-hydrogen", percentage: 99)],
                        subscriptionTier: "PRO", refreshID: id)
        #expect(a.supportsModel(model) && a.effectiveQuotaPercentage(forModelHint: model) == 0)
        #expect(a.quotaObservation(forModelHint: model, refreshID: id) == .fresh(0))
        #expect(a.quotaObservation(forModelHint: model, refreshID: UUID()) == .stale(0))
        #expect(a.quotaObservation(forModelHint: "gemini-pro-orchestrator-carbon", refreshID: id) == .unknown)
        var b = a
        b.id = "bob"
        b.email = "bob@example.com"
        #expect(AccountRotation.pickNextForRotation(accounts: [a, b], currentRefreshToken: nil, modelHint: model) == nil)
    }

    @Test("Malformed Google catalogs preserve history, authoritative empty catalogs are distinct, and warm-ups require generation data")
    func googleBodyValidation() throws {
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AccountStore(fileURL: dir.appendingPathComponent("accounts.json"))
        let account = fixtureAccount()
        try store.upsert(account)
        for json in [#"{"models":{"gemini-4-neon":{"displayName":"Neon","quotaInfo":{"remainingFraction":true}}}}"#,
                     #"{"models":{"gemini-4-neon":{"displayName":"Neon","quotaInfo":{"resetTime":"bad"}}}}"#, #"{"models":{},"error":{"code":403}}"#] {
            #expect(GoogleAPIClient.parseModelCatalog(Data(json.utf8)) == nil)
        }
        #expect(GoogleAPIClient.parseModelCatalog(Data(#"{"models":{}}"#.utf8)) == [])
        var failed = account
        failed.quota = .init(lastUpdated: 200)
        failed.lastError = "bad catalog"
        failed.lastErrorAt = 200
        #expect(try store.mergeExisting([failed]).accounts.first?.quota?.models == account.quota?.models)
        for body in ["", "<html>", "{}", #"{"response":{"error":{"code":403},"candidates":[{"finishReason":"STOP"}]}}"#,
                     #"{"candidates":[{"finishReason":"unknown"}]}"#, #"{"candidates":[{"content":{"parts":[{}]}}]}"#,
                     #"{"candidates":[{"content":{"parts":[{"functionCall":{"name":""}},{"inlineData":{"data":""}}]}}]}"#] {
            #expect(!GoogleAPIClient.isGenerationResponse(Data(body.utf8)))
        }
        #expect(GoogleAPIClient.isGenerationResponse(Data(#"{"response":{"candidates":[{"content":{"parts":[{"text":"ok"}]}}]}}"#.utf8)))
    }

    @Test("Opaque Keychain snapshots fail closed; file-only switches preserve history and roll back failed owner writes")
    func localCredentialTransactions() throws {
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        #expect(try CLICredentialStore.restorableSecret(nil) == nil)
        #expect(throws: CLICredentialError.self) { try CLICredentialStore.restorableSecret("opaque") }
        let gemini = dir.appendingPathComponent(".gemini")
        try FileManager.default.createDirectory(at: gemini, withIntermediateDirectories: true)
        let history = gemini.appendingPathComponent("google_accounts.json")
        let owner = gemini.appendingPathComponent("cli_global_owner.json")
        let original = Data(#"{"active":"bob@example.com","old":["alice@example.com","carol@example.com"],"custom":42}"#.utf8)
        try original.write(to: history)
        try Data("{".utf8).write(to: owner)
        let account = fixtureAccount()
        #expect(throws: Error.self) { try CLICredentialStore.switchActiveCLIAccount(account, homeDirectory: dir) }
        #expect(try Data(contentsOf: history) == original)
        #expect(CLICredentialStore.readLocalFileCredentials(homeDirectory: dir) == nil)
        try FileManager.default.removeItem(at: owner)
        let baseline = try CLICredentialStore.globalSnapshot(homeDirectory: dir)
        #expect(try CLICredentialStore.switchActiveCLIAccount(account, expected: baseline, homeDirectory: dir))
        #expect(try !CLICredentialStore.switchActiveCLIAccount(account, expected: baseline, homeDirectory: dir))
        let json = try jsonObject(Data(contentsOf: history))
        #expect(json["old"] as? [String] == ["carol@example.com", "bob@example.com"])
        #expect(json["custom"] as? Int == 42)
    }

    @Test("Application support migration retries incomplete copies without overwriting newer files or following links")
    func migrationRetry() throws {
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fm = FileManager.default
        let legacy = dir.appendingPathComponent("OpenAGPatcher"), target = dir.appendingPathComponent("OpenAGManager")
        let blocker = target.appendingPathComponent("sub")
        try fm.createDirectory(at: legacy.appendingPathComponent("sub"), withIntermediateDirectories: true)
        try fm.createDirectory(at: target, withIntermediateDirectories: true)
        try Data("old".utf8).write(to: legacy.appendingPathComponent("config"))
        try Data("new".utf8).write(to: target.appendingPathComponent("config"))
        try Data("nested".utf8).write(to: legacy.appendingPathComponent("sub/config"))
        try fm.createSymbolicLink(at: legacy.appendingPathComponent("link"), withDestinationURL: target)
        try Data().write(to: blocker)
        #expect(throws: POSIXError(.ENOTDIR)) { try SystemOps.migrateAppSupport(in: dir) }
        try fm.removeItem(at: blocker)
        try SystemOps.migrateAppSupport(in: dir)
        #expect(try Data(contentsOf: target.appendingPathComponent("config")) == Data("new".utf8))
        #expect(try Data(contentsOf: blocker.appendingPathComponent("config")) == Data("nested".utf8))
        #expect(!fm.fileExists(atPath: target.appendingPathComponent("link").path))
    }

    // MARK: - Statistics and CLI safety

    @Test("Statistics checked load, transient read failure, UUID merge and generation-guarded clear")
    func usageStoreTransactions() throws {
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("stats.json")
        let a = UsageStatsStore(fileURL: file), b = UsageStatsStore(fileURL: file)
        let empty = try a.loadChecked()
        #expect(empty.events.isEmpty && empty.generation == 0)
        let first = UsageEvent(model: "first", provider: "local", statusCode: 200, durationMs: 1)
        let next = UsageEvent(model: "next", provider: "local", statusCode: 200, durationMs: 2)
        try a.saveDelta([first], expectedGeneration: 0)
        let bytes = try Data(contentsOf: file)
        try Data("{".utf8).write(to: file)
        #expect(throws: DecodingError.self) { try b.loadChecked() }
        #expect(throws: DecodingError.self) { try b.saveDelta([next], expectedGeneration: 0) }
        #expect(try Data(contentsOf: file) == Data("{".utf8))
        try bytes.write(to: file)
        let stale = try b.saveDelta([next, next], expectedGeneration: 0)
        #expect(Set(stale.events.map(\.id)) == [first.id, next.id] && stale.events.count == 2)
        let cleared = try a.clearAll(expectedGeneration: 0)
        #expect(cleared.events.isEmpty && cleared.generation == 1)
        try a.saveDelta([next], expectedGeneration: 1)
        #expect(throws: UsageStatsStore.StoreError.generationChanged) { try b.save(stale) }
        #expect(throws: UsageStatsStore.StoreError.generationChanged) { try b.saveDelta([first], expectedGeneration: 0) }
        #expect(throws: UsageStatsStore.StoreError.generationChanged) { try b.clearAll(expectedGeneration: 0) }
        #expect(try b.loadChecked().events == [next])
    }

    private final class TestBundleMarker: NSObject {}

    @Test("Separate statistics writer processes serialize through the sibling store lock")
    func statsProcessWriters() throws {
        // Re-enter only this test in fresh SwiftPM workers, never fork a running Swift runtime.
        let key = "OPENAG_TEST_STATS_WORKER"
        if let value = ProcessInfo.processInfo.environment[key], let uuid = UUID(uuidString: value) {
            let dir = FileManager.default.temporaryDirectory.appendingPathComponent(uuid.uuidString)
            let store = UsageStatsStore(fileURL: dir.appendingPathComponent("stats.json"))
            let event = UsageEvent(model: "worker-\(getpid())", provider: "local", statusCode: 200, durationMs: 1)
            try Data().write(to: dir.appendingPathComponent("ready-\(getpid())"))
            try store.saveDelta([event, event], expectedGeneration: 0)
            return
        }
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = UsageStatsStore(fileURL: dir.appendingPathComponent("stats.json"))
        let seed = UsageEvent(model: "seed", provider: "local", statusCode: 200, durationMs: 1)
        try store.append(seed)
        let executable = try #require(Bundle.main.executableURL)
        let bundle = try #require(Bundle(for: TestBundleMarker.self).executableURL)
        let workers = [Process(), Process(), Process()]
        try withExtendedLifetime(StoreLock(store.fileURL)) {
            for process in workers {
                process.executableURL = executable
                var args = ["--filter", "statsProcessWriters", "--testing-library", "swift-testing"]
                if executable.lastPathComponent == "swiftpm-testing-helper" {
                    args = ["--test-bundle-path", bundle.path] + args
                }
                process.arguments = args
                var env = ProcessInfo.processInfo.environment
                env[key] = dir.lastPathComponent
                process.environment = env
                process.standardOutput = FileHandle.nullDevice
                process.standardError = FileHandle.nullDevice
                try process.run()
            }
            var ready = 0
            for _ in 0..<300 {
                ready = try FileManager.default.contentsOfDirectory(atPath: dir.path).filter { $0.hasPrefix("ready-") }.count
                if ready == workers.count || workers.contains(where: { !$0.isRunning }) { break }
                usleep(10_000)
            }
            #expect(ready == workers.count)
            #expect(workers.allSatisfy { $0.isRunning })
            let bytes = try Data(contentsOf: store.fileURL)
            #expect(try JSONDecoder().decode(UsageStatsDatabase.self, from: bytes).events == [seed])
        }
        for _ in 0..<300 where workers.contains(where: { $0.isRunning }) { usleep(10_000) }
        for process in workers {
            if process.isRunning { process.terminate(); Issue.record("Stats worker timed out") }
            process.waitUntilExit()
            #expect(process.terminationStatus == 0)
        }
        let events = try store.loadChecked().events
        #expect(events.count == workers.count + 1)
        #expect(Set(events.map(\.model)) == Set(["seed"] + workers.map { "worker-\($0.processIdentifier)" }))
    }

    @MainActor @Test("Manager clear retains new arrivals and termination drains them even after an earlier failed clear")
    func statsClearInFlight() async throws {
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        for fail in [true, false] {
            let store = UsageStatsStore(fileURL: dir.appendingPathComponent("stats-\(fail).json"))
            if fail { try Data("{".utf8).write(to: store.fileURL) }
            var failures = 0
            let stats = StatsEngine(store: store, cliReader: .init(sources: []), logSink: { _, _ in failures += 1 })
            func record(_ model: String) {
                stats.record(log: .init(method: "POST", path: "/v1/messages", requestedModel: model, resolvedModel: model,
                                        routeLabel: "Codex", statusCode: 200, durationMs: 5))
            }
            record("before")
            stats.clearAll()
            record("after")
            if fail {
                for _ in 0..<200 where failures < 2 { try await Task.sleep(for: .milliseconds(5)) }
                #expect(failures == 2)
                try FileManager.default.removeItem(at: store.fileURL)
            }
            await stats.flushForTermination()
            let models = try store.loadChecked().events.map(\.model).sorted()
            #expect(models == (fail ? ["after", "before"] : ["after"]))
        }
    }

    @MainActor @Test("Manager quit cannot rebase pending events onto a generation cleared by another writer")
    func statsExternalClear() async throws {
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = UsageStatsStore(fileURL: dir.appendingPathComponent("stats.json"))
        let external = UsageStatsStore(fileURL: store.fileURL)
        let seed = UsageEvent(model: "seed", provider: "local", statusCode: 200, durationMs: 1)
        try external.append(seed)
        let stats = StatsEngine(store: store, cliReader: .init(sources: []))
        for _ in 0..<200 where stats.events.isEmpty { try await Task.sleep(for: .milliseconds(5)) }
        try #require(stats.events == [seed])
        stats.record(log: .init(method: "POST", path: "/v1/messages", requestedModel: "stale", resolvedModel: "stale",
                                routeLabel: "Codex", statusCode: 200, durationMs: 1))
        try external.clearAll(expectedGeneration: 0)
        await stats.flushForTermination()
        #expect(try external.loadChecked().events.isEmpty)
        #expect(stats.events.isEmpty)
    }

    @Test("Normalized token components and a real Other model stay distinct from the chart tail")
    func usageComposition() throws {
        let event = UsageEvent(model: "Other", provider: "local", statusCode: 200, durationMs: 1,
                               inputTokens: 100, outputTokens: 50, cacheReadTokens: 90, cacheWriteTokens: 80, reasoningTokens: 200)
        #expect(event.cacheReadTokens == 90 && event.cacheWriteTokens == 10 && event.reasoningTokens == 50)
        var object = try jsonObject(JSONEncoder().encode(event))
        for key in ["cacheReadTokens", "cacheWriteTokens", "reasoningTokens"] { object[key] = Int.max }
        let decoded = try JSONDecoder().decode(UsageEvent.self, from: JSONSerialization.data(withJSONObject: object))
        #expect(decoded.cacheReadTokens == 100 && decoded.cacheWriteTokens == 0 && decoded.reasoningTokens == 50)
        let events = [event] + (1...8).map { UsageEvent(model: "m\($0)", provider: "local", statusCode: 200, durationMs: 1, inputTokens: $0 * 10) }
        let snapshot = UsageAnalytics.compute(events: events, range: .day24h)
        let slices = snapshot.timeBuckets.flatMap(\.modelSlices)
        #expect(slices.first { $0.id == "Other (model)" }?.tokens == 150)
        #expect(slices.first { $0.id == "Other" }?.tokens == 60)
        #expect(Set(snapshot.topTimeSeriesModels).count == 7)
        #expect(slices.reduce(0) { $0 + $1.tokens } == 510)
    }

    @Test("SQLite error-only generations retain original fallback timestamps; request token limits do not trigger account rotation")
    func errorOnlyRows() throws {
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("conversation.db")
        var db: OpaquePointer?
        try #require(sqlite3_open(url.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        try #require(sqlite3_exec(db, "CREATE TABLE gen_metadata(idx INTEGER PRIMARY KEY, data BLOB)", nil, nil, nil) == SQLITE_OK)
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        func insert(_ message: String, age: TimeInterval) throws {
            // Top-level protobuf field 5 only, no field 1 or steps.
            let blob = Data([0x2a, UInt8(message.utf8.count)]) + Data(message.utf8)
            let hex = blob.map { String(format: "%02x", $0) }.joined()
            let sql = "INSERT INTO gen_metadata(data) VALUES(X'\(hex)')"
            try #require(sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK)
            try FileManager.default.setAttributes([.modificationDate: now.addingTimeInterval(-age)], ofItemAtPath: url.path)
        }
        let reader = AntigravityCLIStatsReader(sources: [.init(url: dir, providerLabel: "agy CLI", endpointTag: "agy-cli")])
        try insert("HTTP 503 unavailable", age: 3600)
        let before = try #require(reader.loadEvents(now: now).first)
        #expect(before.statusCode == 503 && before.timestamp == 1_799_996_400)
        let text = "RESOURCE_EXHAUSTED (code 429): input-token-limit exceeded; quota exhausted"
        for limit in ["context_length", "input-token-limit", "maximum context", "prompt too long", "payload too large"] {
            let banner = "RESOURCE_EXHAUSTED (code 429): \(limit) exceeded. Resets in 1h."
            #expect(CLIQuotaErrorClassifier.classifyGenMetadataError(banner) == nil)
            #expect(CLIQuotaErrorClassifier.classifyPTYOutput(banner) == nil)
        }
        try insert(text, age: 60)
        let after = reader.loadEvents(now: now)
        #expect(after.count == 2 && after.contains(before))
        #expect(after.first { $0.statusCode == 429 }?.timestamp == 1_799_999_940)
        #expect(CLIConversationMonitor.latestGenRow(in: url)?.error == text)
        #expect(CLIConversationMonitor.findRecentQuotaErrorInAnyDB(in: dir, baselineMtimes: [:], modifiedAfter: 0) == nil)
    }

    @Test("Scanner rejects impossible anchor and length combinations without evaluating the verifier")
    func scannerExtremeBounds() {
        for (offset, length) in [(Int.max, 1), (Int.max, Int.max), (0, Int.max), (0, Int.min)] {
            let matches = BinaryScanner.findMatches(in: Data([1]), anchor: [1], anchorOffset: offset, patternLength: length) { _, _ in
                Issue.record("Out-of-range verification")
                return true
            }
            #expect(matches.isEmpty)
        }
    }

    @Test("Split terminal replies and bracketed paste cannot submit prompts; unsafe terminal controls are stripped")
    func splitCLIInput() {
        let now = DispatchTime.now()
        var parser = CLIInputClassifier()
        for chunk in ["\u{1B}", "[12;", "9R", "\u{1B}[20", "0~paste\r\n", "more\u{1B}[2", "01~"] {
            let state = parser.consume(Array(chunk.utf8)[...], now: now)
            #expect(!state.hasRealKeystroke && !state.hasEnterKey)
        }
        _ = parser.consume([27, 91, 49], now: now)
        let enter = parser.consume([51, 117], now: now)
        #expect(enter.hasEnterKey && enter.hasRealKeystroke)
        _ = parser.consume([27], now: now)
        let expired = parser.expireEscape(now: now + .milliseconds(81))
        #expect(expired)
        #expect(terminalSafe("\u{1b}[31mred\u{1b}[0m\r\n\u{7}ok\u{1b}]0;title\u{7}") == "redok")
    }

    @Test("Pool numeric selectors cannot fall through to matching emails; log tailer refuses FIFOs")
    func numericAndFIFO() throws {
        var account = fixtureAccount()
        account.email = "999@example.com"
        for selector in ["0", "99", "999", String(repeating: "9", count: 40)] {
            let result = AGYPoolSelector.selectAccount(selector: selector, from: [account])
            #expect(result == .failure(.accountNotFound(selector)))
        }
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        let fifo = dir.appendingPathComponent("log")
        try #require(mkfifo(fifo.path, 0o600) == 0)
        let fd = open(fifo.path, O_RDWR | O_NONBLOCK)
        try #require(fd >= 0)
        defer { Darwin.close(fd) }
        let text = "model=gemini-4-neon\n"
        _ = text.withCString { Darwin.write(fd, $0, strlen($0)) }
        #expect(CLILogFileTailer(url: fifo).poll() == nil)
        var readback = [UInt8](repeating: 0, count: 64)
        #expect(Darwin.read(fd, &readback, readback.count) == text.utf8.count)
    }

    @Test("StoreLock reports timeout and cancellation separately, and releases the inode")
    func boundedLock() throws {
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        let file = dir.appendingPathComponent("locked")
        withExtendedLifetime(try StoreLock(file)) {
            #expect(throws: POSIXError(.ETIMEDOUT)) { try StoreLock(file, timeout: 0.01) }
            var polls = 0
            #expect(throws: CancellationError.self) {
                try StoreLock(file, timeout: 1, isCancelled: { polls += 1; return polls > 1 })
            }
        }
        _ = try StoreLock(file, timeout: 0)
    }

    @Test("Leases require exact kernel start identity and propagate persistence errors")
    func leaseIdentity() throws {
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("leases.json")
        let pid = getpid()
        try AGYPoolLeaseStore.register(pid: pid, accountId: "alice", in: url)
        let live = try #require(try AGYPoolLeaseStore.loadLiveLeases(from: url).first)
        let sec = try #require(live.startSeconds), usec = try #require(live.startMicroseconds)
        let reused = AGYPoolLease(pid: pid, accountId: live.accountId, startedAt: live.startedAt,
                                  startSeconds: sec, startMicroseconds: (usec + 1) % 1_000_000)
        try JSONEncoder().encode([reused]).write(to: url)
        #expect(try AGYPoolLeaseStore.activeCounts(from: url).isEmpty)
        try Data("{".utf8).write(to: url)
        #expect(throws: Error.self) { try AGYPoolLeaseStore.register(pid: pid, accountId: "bob", in: url) }
        #expect(throws: Error.self) { try AGYPoolLeaseStore.unregister(pid: pid, in: url) }
        #expect(try Data(contentsOf: url) == Data("{".utf8))
        #expect(throws: Error.self) { try AGYPoolLeaseStore.register(pid: pid, accountId: "bob", in: url.appendingPathComponent("child")) }
    }

    // MARK: - 1. SystemOps.runProcess (>64KB stdout pipe deadlock regression)

    @Test("SystemOps.runProcess drains >200KB stdout & 32KB stderr without pipe deadlock")
    func runProcessLargeStdoutNoDeadlock() {
        let start = CFAbsoluteTimeGetCurrent()
        let res = SystemOps.runProcess(
            "/bin/sh",
            arguments: ["-c", "dd if=/dev/zero bs=1024 count=200 2>/dev/null | tr '\\0' 'A'; dd if=/dev/zero bs=1024 count=32 2>/dev/null | tr '\\0' 'E' >&2"],
            timeout: 5
        )
        let elapsed = CFAbsoluteTimeGetCurrent() - start
        #expect(res.exitCode == 0)
        #expect(res.stdout.utf8.count == 200 * 1024)
        #expect(res.stderr.utf8.count == 32 * 1024)
        #expect(elapsed < 4.0)
    }

    // MARK: - 2. AccountStore thread-safety, upsertMany & updateToken (no lost updates)

    @Test("AccountStore upsertMany & concurrent updateToken preserve quotas without lost updates")
    func accountStoreUpsertManyAndConcurrentUpdateToken() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("openag-store-race-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        let store = AccountStore(fileURL: tmp.appendingPathComponent("accounts.json"))
        let initial = (0..<6).map { i in
            ManagedAccount(
                id: "acc-\(i)",
                email: "user\(i)@example.com",
                token: OAuthTokenData(accessToken: "old-\(i)", refreshToken: "rt-\(i)"),
                quota: AccountQuota(subscriptionTier: "g1-pro-tier", lastUpdated: 100)
            )
        }
        try store.upsertMany(initial)

        let refreshedQuota = ManagedAccount(
            id: "acc-0",
            email: "user0@example.com",
            token: OAuthTokenData(accessToken: "old-0", refreshToken: "rt-0"),
            quota: AccountQuota(
                quotaGroups: [QuotaGroup(displayName: "Gemini", buckets: [QuotaBucket(bucketId: "5h", window: "5h", remainingFraction: 0.91, resetTime: "")])],
                subscriptionTier: "g1-pro-tier",
                lastUpdated: 999
            )
        )
        try store.upsertMany([refreshedQuota])
        try store.updateToken(
            accountId: "acc-0",
            email: "user0@example.com",
            token: OAuthTokenData(accessToken: "fresh-token-0", refreshToken: "rt-0", expiryTimestamp: 2_000_000_000)
        )

        let db = store.load()
        #expect(db.accounts.count == 6)
        let acc0 = try #require(db.accounts.first { $0.email == "user0@example.com" })
        #expect(acc0.token.accessToken == "fresh-token-0")
        #expect(acc0.quota?.lastUpdated == 999)
        #expect(acc0.quota?.quotaGroups.first?.buckets.first?.percentage == 91)

        // Concurrent read/write stress across threads
        let group = DispatchGroup()
        for t in 0..<20 {
            group.enter()
            DispatchQueue.global().async {
                defer { group.leave() }
                if t % 2 == 0 {
                    _ = try? store.updateToken(
                        accountId: "acc-\(t % 6)",
                        email: "user\(t % 6)@example.com",
                        token: OAuthTokenData(accessToken: "tok-\(t)", refreshToken: "rt-\(t % 6)")
                    )
                } else {
                    _ = store.load()
                }
            }
        }
        #expect(group.wait(timeout: .now() + 5) == .success)
        #expect(store.load().accounts.count == 6)
    }

    // MARK: - 3. LocalProxyServer (NWListener): strict HTTP framing (Content-Length & chunked)

    @Test("LocalProxyServer rejects truncated Content-Length & malformed chunked bodies while accepting valid chunked")
    func localProxyStrictHTTPFramingAndLiveEndpoints() async throws {
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        let server = LocalProxyServer(config: ProxyConfig(port: 0, apiKey: "test-secret", requireAuth: true), codexStore: try pool(dir))
        try server.start(port: 0)
        defer { server.stop() }
        let port = server.activePort
        #expect(port > 0)

        // 1. /health returns 200
        let (healthData, healthResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/health")!)
        #expect((healthResp as? HTTPURLResponse)?.statusCode == 200)
        #expect((String(data: healthData, encoding: .utf8) ?? "").contains("\"status\":\"ok\""))

        // 2. Valid chunked POST /v1/messages/count_tokens succeeds
        let chunkBody = "{\"messages\":[{\"role\":\"user\",\"content\":\"hello world\"}]}"
        let chunkHex = String(chunkBody.utf8.count, radix: 16)
        let validChunkedReq = "POST /v1/messages/count_tokens HTTP/1.1\r\nHost: 127.0.0.1\r\nx-api-key: test-secret\r\nTransfer-Encoding: chunked\r\n\r\n\(chunkHex)\r\n\(chunkBody)\r\n0\r\n\r\n"
        let validResp = sendRawTCP(port: port, payload: Data(validChunkedReq.utf8), halfCloseWrite: true)
        let validStr = String(data: validResp, encoding: .utf8) ?? ""
        #expect(validStr.contains("200 OK") && validStr.contains("input_tokens"))

        // 3. Truncated Content-Length must NOT be forwarded as valid 200
        let truncatedCL = "POST /v1/messages/count_tokens HTTP/1.1\r\nHost: 127.0.0.1\r\nx-api-key: test-secret\r\nContent-Length: 500\r\n\r\n{\"partial\":true"
        let truncResp = sendRawTCP(port: port, payload: Data(truncatedCL.utf8), halfCloseWrite: true)
        let truncStr = String(data: truncResp, encoding: .utf8) ?? ""
        #expect(truncStr.contains("400 Bad Request"))

        // 4. Malformed / truncated chunked body must be rejected
        let badChunked = "POST /v1/messages/count_tokens HTTP/1.1\r\nHost: 127.0.0.1\r\nx-api-key: test-secret\r\nTransfer-Encoding: chunked\r\n\r\n20\r\nshort"
        let badResp = sendRawTCP(port: port, payload: Data(badChunked.utf8), halfCloseWrite: true)
        let badStr = String(data: badResp, encoding: .utf8) ?? ""
        #expect(badStr.contains("400 Bad Request"))
    }

    // MARK: - 4. LocalProxyServer: Client disconnect cancels upstream stream + TTFT/token telemetry

    @Test("LocalProxyServer tracks TTFT & token usage and cancels upstream stream on client disconnect")
    func localProxyUpstreamTelemetryAndClientDisconnectCancellation() async throws {
        let upstream = MockOpenAIUpstreamServer()
        let upPort = try upstream.start()
        defer { upstream.stop() }

        let prov = CustomAPIProvider(
            id: "mock-up",
            name: "MockUpstream",
            protocolKind: .openai,
            baseURL: "http://127.0.0.1:\(upPort)",
            apiKey: "sk-mock",
            defaultModel: "mock-fast",
            models: ["mock-fast", "mock-slow", "mock-drop"],
            enabled: true
        )

        // Verify /v1/models discovery on CustomAPIProvider
        let fetched = try await prov.fetchAvailableModels()
        #expect(fetched == ["mock-fast", "mock-slow"])

        let cfg = ProxyConfig(
            port: 0,
            apiKey: "sk-local",
            requireAuth: false,
            defaultTargetId: prov.id,
            antigravityEnabled: false,
            codexEnabled: false,
            providers: [prov]
        )
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        let proxy = LocalProxyServer(config: cfg, codexStore: try pool(dir))
        let logBox = LogRecorder()
        proxy.onRequestLog = { entry in
            logBox.append(entry)
        }
        try proxy.start(port: 0)
        defer { proxy.stop() }

        // A) Normal OpenAI -> Anthropic cross-protocol stream: verify TTFT + token usage telemetry
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(proxy.activePort)/v1/messages")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("""
        {"model":"mock-fast","stream":true,"max_tokens":64,"messages":[{"role":"user","content":"hi"}]}
        """.utf8)
        let (streamData, streamResp) = try await URLSession.shared.data(for: req)
        #expect((streamResp as? HTTPURLResponse)?.statusCode == 200)
        let sseText = String(data: streamData, encoding: .utf8) ?? ""
        #expect(sseText.contains("Hello from mock"))

        try await Task.sleep(nanoseconds: 100_000_000)
        let fastLog = logBox.last
        #expect(fastLog?.statusCode == 200)
        #expect(fastLog?.ttftMs != nil)
        #expect(fastLog?.inputTokens == 120)
        #expect(fastLog?.outputTokens == 45)

        // B) Slow stream where client abruptly disconnects after first chunk: upstream must stop early
        let slowReqBody = Data("""
        {"model":"mock-slow","stream":true,"max_tokens":64,"messages":[{"role":"user","content":"slow"}]}
        """.utf8)
        let rawSlowReq = "POST /v1/messages HTTP/1.1\r\nHost: 127.0.0.1\r\nContent-Type: application/json\r\nContent-Length: \(slowReqBody.count)\r\n\r\n" + String(data: slowReqBody, encoding: .utf8)!
        let fd = connectLoopback(port: proxy.activePort)
        #expect(fd >= 0)
        _ = rawSlowReq.withCString { ptr in Darwin.send(fd, ptr, strlen(ptr), 0) }
        var recvBuf = [UInt8](repeating: 0, count: 4096)
        let firstBytes = Darwin.recv(fd, &recvBuf, recvBuf.count, 0)
        #expect(firstBytes > 0)
        // Abruptly close client socket (simulates Esc / Ctrl-C in Claude Code)
        Darwin.close(fd)

        for _ in 0..<25 {
            try await Task.sleep(nanoseconds: 100_000_000)
            if logBox.contains(where: { $0.requestedModel == "mock-slow" }) { break }
        }

        let chunksSentByUpstream = upstream.slowChunksSent
        #expect(chunksSentByUpstream < 40)

        // C) Mid-stream upstream error MUST emit a valid SSE error event inside chunked framing
        //    and NEVER inject raw `HTTP/1.1 502` headers into the chunked body (prevents InvalidHTTPResponse)
        var dropReq = URLRequest(url: URL(string: "http://127.0.0.1:\(proxy.activePort)/v1/messages")!)
        dropReq.httpMethod = "POST"
        dropReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        dropReq.httpBody = Data("""
        {"model":"mock-drop","stream":true,"max_tokens":64,"messages":[{"role":"user","content":"drop"}]}
        """.utf8)
        let (dropData, dropResp) = try await URLSession.shared.data(for: dropReq)
        #expect((dropResp as? HTTPURLResponse)?.statusCode == 200)
        let dropText = String(data: dropData, encoding: .utf8) ?? ""
        #expect(dropText.contains("event: error"), "Mid-stream drop must emit SSE error event: \(dropText)")
        #expect(!dropText.contains("HTTP/1.1 502"), "Must never inject raw HTTP/1.1 502 inside chunked SSE body")
    }

    // MARK: - 5. QuotaFormatting & Multi-Model Custom Provider Routing

    @Test("QuotaFormatting relative updated labels")
    func quotaFormattingRelativeUpdated() {
        let now = Date(timeIntervalSince1970: 1_700_000_000)
        let ts = Int64(now.timeIntervalSince1970)
        #expect(QuotaFormatting.formatRelativeUpdated(ts - 2, now: now) == "just now")
        #expect(QuotaFormatting.formatRelativeUpdated(ts - 42, now: now) == "42s ago")
        #expect(QuotaFormatting.formatRelativeUpdated(ts - 300, now: now) == "5m ago")
        #expect(QuotaFormatting.formatRelativeUpdated(ts - 7200, now: now) == "2h ago")
        #expect(QuotaFormatting.formatRelativeUpdated(ts - 172_800, now: now) == "2d ago")
    }

    @Test("CustomAPIProvider multi-model catalog & routing")
    func customProviderMultiModelRoutingAndCatalog() {
        let prov = CustomAPIProvider(
            id: "openrouter-1",
            name: "OpenRouter",
            protocolKind: .openai,
            baseURL: "https://openrouter.ai/api",
            apiKey: "sk-or-test",
            defaultModel: "anthropic/claude-sonnet-4",
            models: ["openai/o3-mini", "meta-llama/llama-4-maverick"],
            enabled: true
        )
        let cfg = ProxyConfig(
            defaultTargetId: ProxyConfig.antigravityTargetId,
            antigravityEnabled: true,
            codexEnabled: true,
            providers: [prov]
        )
        let catalogIds = cfg.catalogModels().map(\.id)
        #expect(catalogIds.contains("openai/o3-mini"))
        #expect(catalogIds.contains("meta-llama/llama-4-maverick"))

        let r1 = cfg.resolveRoute(for: "openai/o3-mini")
        #expect(r1.targetId == "openrouter-1")
        #expect(r1.mappedModel == "openai/o3-mini")
    }

    @Test("GoogleAPIClient warm-up target selection & minimal payload")
    func warmUpTargetSelectionAndPayload() {
        let geminiOnlyAcc = ManagedAccount(
            email: "trial@example.com",
            token: OAuthTokenData(accessToken: "a", refreshToken: "r"),
            quota: AccountQuota(
                quotaGroups: [QuotaGroup(displayName: "Gemini Models", buckets: [])],
                projectId: "proj-1"
            )
        )
        let proAcc = ManagedAccount(
            email: "pro@example.com",
            token: OAuthTokenData(accessToken: "a", refreshToken: "r"),
            quota: AccountQuota(
                quotaGroups: [
                    QuotaGroup(displayName: "Gemini Models", buckets: []),
                    QuotaGroup(displayName: "Claude and GPT models", buckets: [])
                ],
                projectId: "proj-2"
            )
        )

        let t1 = GoogleAPIClient.warmUpTargets(for: geminiOnlyAcc, scope: .all)
        #expect(t1.map(\.groupLabel) == ["Gemini"])
        #expect(t1[0].candidateModels.first == "gemini-4-hydrogen-low")

        let t2 = GoogleAPIClient.warmUpTargets(for: proAcc, scope: .all)
        #expect(t2.map(\.groupLabel) == ["Gemini", "Claude"])
        #expect(t2[1].candidateModels.first == "claude-sonnet-5-5-low")

        let t3 = GoogleAPIClient.warmUpTargets(for: proAcc, scope: .claudeOnly)
        #expect(t3.map(\.groupLabel) == ["Claude"])

        let payload = GoogleAPIClient.buildWarmUpPayload(model: "gemini-3-flash", projectId: "proj-2")
        #expect((payload["project"] as? String) == "proj-2")
        #expect((payload["model"] as? String) == "gemini-3-flash")
        let req = payload["request"] as? [String: Any]
        let genCfg = req?["generationConfig"] as? [String: Any]
        #expect((genCfg?["maxOutputTokens"] as? Int) == 1)
    }

    // MARK: - 6. Security & Framing Regressions (Overflow, CORS, Expect 100-continue, Encoded Model ID)

    @Test("LocalProxyServer rejects chunked int overflow, omits wildcard CORS & 204 Content-Length, handles Expect 100-continue and encoded model IDs")
    func localProxySecurityAndFramingRegressions() async throws {
        let prov = CustomAPIProvider(
            id: "or-1",
            name: "OpenRouter",
            protocolKind: .openai,
            baseURL: "https://openrouter.ai/api",
            apiKey: "sk-or-test",
            defaultModel: "anthropic/claude-sonnet-4",
            enabled: true
        )
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        let server = LocalProxyServer(config: ProxyConfig(port: 0, apiKey: "secret", requireAuth: false, providers: [prov]), codexStore: try pool(dir))
        try server.start(port: 0)
        defer { server.stop() }
        let port = server.activePort

        // 1. Chunked size integer overflow (0x7fffffffffffffff) must be rejected cleanly without crashing
        let overflowReq = "POST /v1/messages/count_tokens HTTP/1.1\r\nHost: 127.0.0.1\r\nTransfer-Encoding: chunked\r\n\r\n7fffffffffffffff\r\nabc\r\n"
        let overflowResp = String(data: sendRawTCP(port: port, payload: Data(overflowReq.utf8), halfCloseWrite: true), encoding: .utf8) ?? ""
        #expect(overflowResp.contains("400 Bad Request"))

        // 2. No wildcard CORS header on /health or OPTIONS; OPTIONS 204 must omit Content-Length
        let healthRaw = String(data: sendRawTCP(port: port, payload: Data("GET /health HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".utf8), halfCloseWrite: true), encoding: .utf8) ?? ""
        #expect(healthRaw.contains("200 OK"))
        #expect(!healthRaw.lowercased().contains("access-control-allow-origin: *"))

        let optRaw = String(data: sendRawTCP(port: port, payload: Data("OPTIONS /v1/messages HTTP/1.1\r\nHost: 127.0.0.1\r\n\r\n".utf8), halfCloseWrite: true), encoding: .utf8) ?? ""
        #expect(optRaw.contains("204 No Content"))
        #expect(!optRaw.lowercased().contains("access-control-allow-origin: *"))
        #expect(!optRaw.lowercased().contains("content-length:"))

        // 3. Expect: 100-continue receives interim 100 Continue followed by 200 OK
        let body = "{\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}"
        let expectReq = "POST /v1/messages/count_tokens HTTP/1.1\r\nHost: 127.0.0.1\r\nExpect: 100-continue\r\nContent-Length: \(body.utf8.count)\r\n\r\n\(body)"
        let expectRaw = String(data: sendRawTCP(port: port, payload: Data(expectReq.utf8), halfCloseWrite: true), encoding: .utf8) ?? ""
        #expect(expectRaw.contains("HTTP/1.1 100 Continue"))
        #expect(expectRaw.contains("HTTP/1.1 200 OK"))

        // 4. Percent-encoded slash in GET /v1/models/:id
        let (modelData, modelResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/v1/models/anthropic%2Fclaude-sonnet-4")!)
        #expect((modelResp as? HTTPURLResponse)?.statusCode == 200)
        let modelStr = String(data: modelData, encoding: .utf8) ?? ""
        #expect(modelStr.contains("\"id\":\"anthropic\\/claude-sonnet-4\"") || modelStr.contains("\"id\":\"anthropic/claude-sonnet-4\""))
    }

    // MARK: - 7. OAuthLoopbackServer (/favicon.ico resilience & HTML XSS escaping)

    @Test("OAuthLoopbackServer ignores /favicon.ico and HTML-escapes error query params")
    func oauthLoopbackFaviconAndXSSEscaping() async throws {
        // A) /favicon.ico returns 404 without terminating waitForCode, then valid callback succeeds
        let server1 = OAuthLoopbackServer()
        try server1.start()
        defer { server1.stop() }
        let p1 = server1.port
        let s1 = server1.state
        async let codeTask = server1.waitForCode(timeoutSeconds: 5)
        try await Task.sleep(nanoseconds: 50_000_000)

        let (_, favResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(p1)/favicon.ico")!)
        #expect((favResp as? HTTPURLResponse)?.statusCode == 404)

        let (_, wrongState) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(p1)/oauth-callback?error=denied&state=wrong")!)
        #expect((wrongState as? HTTPURLResponse)?.statusCode == 400)
        let (_, okResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(p1)/oauth-callback?code=after_fav_99&state=\(s1)")!)
        #expect((okResp as? HTTPURLResponse)?.statusCode == 200)
        let code = try await codeTask
        #expect(code == "after_fav_99")

        // B) Malicious error query parameter is HTML-escaped
        let server2 = OAuthLoopbackServer()
        try server2.start()
        defer { server2.stop() }
        let p2 = server2.port
        let errWait = Task { try await server2.waitForCode(timeoutSeconds: 5) }
        try await Task.sleep(nanoseconds: 50_000_000)

        let (errHTMLData, errResp) = try await URLSession.shared.data(
            from: URL(string: "http://127.0.0.1:\(p2)/oauth-callback?state=\(server2.state)&error=%3Cscript%3Ealert(1)%3C/script%3E")!
        )
        #expect((errResp as? HTTPURLResponse)?.statusCode == 400)
        let errHTML = String(data: errHTMLData, encoding: .utf8) ?? ""
        #expect(!errHTML.contains("<script>"))
        #expect(errHTML.contains("&lt;script&gt;"))
        _ = await errWait.result
    }

    // MARK: - 8. AccountStore mergeExisting & corrupt JSON protection

    @Test("AccountStore mergeExisting never resurrects deleted accounts and refuses to wipe corrupt JSON")
    func accountStoreMergeExistingAndCorruptProtection() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("openag-merge-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        let fileURL = tmp.appendingPathComponent("accounts.json")
        let store = AccountStore(fileURL: fileURL)

        let a1 = ManagedAccount(id: "id-1", email: "keep@example.com", token: OAuthTokenData(accessToken: "t1", refreshToken: "r1", expiryTimestamp: 100))
        let a2 = ManagedAccount(id: "id-2", email: "delete@example.com", token: OAuthTokenData(accessToken: "t2", refreshToken: "r2", expiryTimestamp: 100))
        try store.upsertMany([a1, a2])

        // Simulate concurrent deletion of a2 + concurrent token refresh of a1
        try store.delete(id: "id-2")
        try store.updateToken(accountId: "id-1", email: "keep@example.com", token: OAuthTokenData(accessToken: "newer-tok", refreshToken: "r1", expiryTimestamp: 999))

        // Background refresh finishes with stale token + deleted account a2
        var staleA1 = a1
        staleA1.quota = AccountQuota(subscriptionTier: "g1-pro-tier", lastUpdated: 500)
        let mergedDB = try store.mergeExisting([staleA1, a2])
        #expect(mergedDB.accounts.count == 1)
        #expect(mergedDB.accounts[0].email == "keep@example.com")
        #expect(mergedDB.accounts[0].token.accessToken == "newer-tok")
        #expect(mergedDB.accounts[0].quota?.lastUpdated == 500)

        // Corrupt JSON on disk must throw rather than wipe
        try Data("{corrupt json".utf8).write(to: fileURL)
        #expect(throws: Error.self) {
            try store.upsert(a1)
        }
        #expect(throws: Error.self) {
            try store.delete(id: "id-1")
        }
    }

    // MARK: - 9. Translator Regressions (null input, tool merge, redacted_thinking, interleaved SSE, schema const)

    @Test("Translators handle null tool_use input, merge tool results, keep redacted_thinking, and handle interleaved SSE tools")
    func translatorBugFixRegressions() throws {
        // 1. Null tool_use.input must not crash NSJSONSerialization
        let nullInputAnthropic = Data("""
        {"id":"m1","content":[{"type":"tool_use","id":"tu1","name":"ping","input":null}],"stop_reason":"tool_use","usage":{"input_tokens":5,"output_tokens":2}}
        """.utf8)
        let oOut = try JSONSerialization.jsonObject(with: ProxyTranslators.anthropicResponseToOpenAI(nullInputAnthropic, requestedModel: "gpt-test")) as? [String: Any]
        let oChoices = oOut?["choices"] as? [[String: Any]]
        let oMsg = oChoices?.first?["message"] as? [String: Any]
        let oTCs = oMsg?["tool_calls"] as? [[String: Any]]
        let oArgs = (oTCs?.first?["function"] as? [String: Any])?["arguments"] as? String
        #expect(oArgs == "{}")

        let codexReq = CodexTranslators.anthropicToCodexResponses([
            "messages": [
                ["role": "assistant", "content": [["type": "tool_use", "id": "tu1", "name": "ping", "input": NSNull()]]]
            ]
        ], resolvedModel: "gpt-6.2-sol")
        let codexInputs = codexReq["input"] as? [[String: Any]]
        #expect((codexInputs?.first?["arguments"] as? String) == "{}")

        // 2. Consecutive role: "tool" messages merge into a single Anthropic user message
        let multiToolReq = ProxyTranslators.openAIRequestToAnthropic([
            "messages": [
                ["role": "user", "content": "Run two tools"],
                ["role": "assistant", "tool_calls": [
                    ["id": "c1", "function": ["name": "t1", "arguments": "{}"]],
                    ["id": "c2", "function": ["name": "t2", "arguments": "{}"]]
                ]],
                ["role": "tool", "tool_call_id": "c1", "content": "res1"],
                ["role": "tool", "tool_call_id": "c2", "content": "res2"]
            ]
        ], model: "claude-sonnet-5-5", stream: false)
        let anthMsgs = (multiToolReq["messages"] as? [[String: Any]]) ?? []
        #expect(anthMsgs.count == 3)
        let mergedBlocks = (anthMsgs[2]["content"] as? [[String: Any]]) ?? []
        #expect(mergedBlocks.count == 2)
        #expect((mergedBlocks[0]["type"] as? String) == "tool_result")
        #expect((mergedBlocks[1]["type"] as? String) == "tool_result")

        // 3. sanitizeAnthropicHistoryForPassthrough preserves redacted_thinking with data, strips unsigned thinking,
        //    and NEVER injects whitespace text blocks into Claude Code's empty system `output_config` messages.
        let cleaned = ProxyTranslators.sanitizeAnthropicHistoryForPassthrough([
            "messages": [
                [
                    "role": "assistant",
                    "content": [
                        ["type": "thinking", "thinking": "unsigned"],
                        ["type": "redacted_thinking", "data": "opaque_redacted_blob"],
                        ["type": "text", "text": "ok"]
                    ]
                ],
                [
                    "role": "system",
                    "content": [[String: Any]](),
                    "output_config": ["effort": "high"]
                ],
                [
                    "role": "system",
                    "content": [["type": "text", "text": "   \n  "]],
                    "output_config": ["effort": "medium"]
                ],
                [
                    "role": "system",
                    "content": [["type": "text", "text": "   "]]
                ],
                [
                    "role": "assistant",
                    "content": [["type": "thinking", "thinking": "only unsigned thinking"]]
                ]
            ]
        ])
        let cleanedMsgs = (cleaned["messages"] as? [[String: Any]]) ?? []
        #expect(cleanedMsgs.count == 4) // bare whitespace-only system message dropped
        let keptBlocks = (cleanedMsgs[0]["content"] as? [[String: Any]]) ?? []
        #expect(keptBlocks.count == 2)
        #expect((keptBlocks[0]["type"] as? String) == "redacted_thinking")
        // Empty system output_config stays `content: []` (zero whitespace text blocks!)
        #expect(((cleanedMsgs[1]["content"] as? [[String: Any]])?.isEmpty) == true)
        #expect(((cleanedMsgs[1]["output_config"] as? [String: Any])?["effort"] as? String) == "high")
        // System message with whitespace-only text + output_config strips whitespace text and keeps `content: []`
        #expect(((cleanedMsgs[2]["content"] as? [[String: Any]])?.isEmpty) == true)
        #expect(((cleanedMsgs[2]["output_config"] as? [String: Any])?["effort"] as? String) == "medium")
        // Assistant message whose only unsigned thinking was stripped gets non-whitespace fallback
        let fallbackBlocks = (cleanedMsgs[3]["content"] as? [[String: Any]]) ?? []
        #expect((fallbackBlocks.first?["text"] as? String)?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false)

        // 4. OpenAIToAnthropicSSEConverter handles interleaved multi-tool chunks + captures input_tokens
        let conv = ProxyTranslators.OpenAIToAnthropicSSEConverter(requestedModel: "deepseek-v4-pro")
        let chunks = [
            Data("{\"id\":\"c1\",\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"id\":\"call_a\",\"function\":{\"name\":\"fn_a\",\"arguments\":\"{\\\"k\\\":\"}},{\"index\":1,\"id\":\"call_b\",\"function\":{\"name\":\"fn_b\",\"arguments\":\"{\\\"x\\\":\"}}]}}]}".utf8),
            Data("{\"id\":\"c1\",\"choices\":[{\"delta\":{\"tool_calls\":[{\"index\":0,\"function\":{\"arguments\":\"1}\"}},{\"index\":1,\"function\":{\"arguments\":\"2}\"}}]},\"finish_reason\":\"tool_calls\"}],\"usage\":{\"prompt_tokens\":77,\"completion_tokens\":19}}".utf8)
        ]
        let events = chunks.flatMap { conv.processOpenAIChunk($0) } + conv.finish()
        let joined = events.joined()
        #expect(joined.contains("\"id\":\"call_a\""))
        #expect(joined.contains("\"id\":\"call_b\""))
        #expect(joined.contains("\\\"k\\\":1"))
        #expect(joined.contains("\\\"x\\\":2"))
        #expect(joined.contains("\"input_tokens\":77"))

        // 5. AnthropicToOpenAISSEConverter fills "{}" for zero-arg tool_use and prioritizes length over tool_calls
        let a2o = ProxyTranslators.AnthropicToOpenAISSEConverter(requestedModel: "claude-sonnet-5-5")
        let a2oEvents = [
            Data("{\"type\":\"content_block_start\",\"index\":0,\"content_block\":{\"type\":\"tool_use\",\"id\":\"tu_zero\",\"name\":\"get_time\"}}".utf8),
            Data("{\"type\":\"content_block_stop\",\"index\":0}".utf8),
            Data("{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"max_tokens\"}}".utf8)
        ].flatMap { a2o.processAnthropicChunk($0) } + a2o.finish()
        let a2oText = a2oEvents.joined()
        #expect(a2oText.contains("\"arguments\":\"{}\""))
        #expect(a2oText.contains("\"finish_reason\":\"length\""))

        // 6. sanitizeSchemaForGemini converts const -> enum + type and strips allOf/not
        let sanitized = ProxyTranslators.sanitizeSchemaForGemini([
            "type": "object",
            "allOf": [["type": "object"]],
            "not": ["type": "null"],
            "properties": [
                "mode": ["const": "fast"],
                "freeform": [String: Any]()
            ]
        ]) as? [String: Any]
        #expect(sanitized?["allOf"] == nil && sanitized?["not"] == nil)
        let props = sanitized?["properties"] as? [String: Any]
        let modeSchema = props?["mode"] as? [String: Any]
        #expect((modeSchema?["type"] as? String) == "string")
        #expect((modeSchema?["enum"] as? [String]) == ["fast"])
        let freeSchema = props?["freeform"] as? [String: Any]
        #expect(freeSchema?["type"] != nil)
    }

    // MARK: - 10. BinaryGate partial-patch detection, ClientConfigHelper resets & Routing

    @Test("BinaryGate detects partially patched multi-site binary and BinaryScanner guards invalid anchorOffset")
    func binaryGatePartialPatchAndScannerBounds() {
        let gate = Gates.cliArm64W2
        let unpatchedSeq: [UInt8] = [
            0x81, 0x15, 0x00, 0xB5,
            0x80, 0x0C, 0x00, 0xB4,
            0x02, 0x20, 0x40, 0x39,
            0x42, 0x0C, 0x00, 0x37,
            0x58, 0x23, 0xFF, 0x97
        ]
        var bytes = [UInt8](repeating: 0x00, count: 128)
        bytes.replaceSubrange(16..<(16 + unpatchedSeq.count), with: unpatchedSeq)
        bytes.replaceSubrange(64..<(64 + unpatchedSeq.count), with: unpatchedSeq)
        // Patch ONLY the first site (offset 24), leaving second site (offset 72) unpatched
        bytes.replaceSubrange(24..<28, with: gate.fixBytes)
        let res = gate.evaluate(in: Data(bytes))
        #expect(res?.kind == .unpatched([72]))

        // Out-of-bounds anchorOffset must return empty instead of crashing
        let oob = BinaryScanner.findMatches(in: Data(bytes), anchor: [0x01, 0x02], anchorOffset: 99, patternLength: 4) { _, _ in true }
        #expect(oob.isEmpty)
    }

    @Test("ClientConfigHelper non-destructive resets, safe snippet JSON, and un-suffixed Claude routing")
    func clientConfigResetsAndRouting() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("openag-reset-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }

        // OpenCode reset preserves other enabled_providers
        let ocDir = tmp.appendingPathComponent(".config/opencode", isDirectory: true)
        try FileManager.default.createDirectory(at: ocDir, withIntermediateDirectories: true)
        try Data("{\"provider\":{\"openag\":{},\"other\":{}},\"enabled_providers\":[\"other\",\"openag\"],\"model\":\"openag/m\"}".utf8)
            .write(to: ocDir.appendingPathComponent("opencode.json"))
        try ClientConfigHelper.resetOpenCode(homeDirectory: tmp)
        let ocRoot = try JSONSerialization.jsonObject(with: Data(contentsOf: ocDir.appendingPathComponent("opencode.json"))) as? [String: Any]
        #expect((ocRoot?["enabled_providers"] as? [String]) == ["other"])

        // Pi reset preserves other enabledModels
        let piDir = tmp.appendingPathComponent(".pi/agent", isDirectory: true)
        try FileManager.default.createDirectory(at: piDir, withIntermediateDirectories: true)
        try Data("{\"defaultProvider\":\"openag\",\"defaultModel\":\"m\",\"enabledModels\":[\"anthropic/*\",\"openag/*\"]}".utf8)
            .write(to: piDir.appendingPathComponent("settings.json"))
        try ClientConfigHelper.resetPi(homeDirectory: tmp)
        let piRoot = try JSONSerialization.jsonObject(with: Data(contentsOf: piDir.appendingPathComponent("settings.json"))) as? [String: Any]
        #expect((piRoot?["enabledModels"] as? [String]) == ["anthropic/*"])

        // openCodeConfigSnippet properly escapes quotes in apiKey
        let snippet = ClientConfigHelper.openCodeConfigSnippet(baseURL: "http://127.0.0.1:8317", apiKey: "sk-\"quoted\"\\key", defaultModel: "claude-sonnet-5-5-high")
        let parsedSnippet = try JSONSerialization.jsonObject(with: Data(snippet.utf8)) as? [String: Any]
        #expect(parsedSnippet != nil)

        // Un-suffixed claude-sonnet-5-5 routes to Antigravity even when Codex is default,
        // while custom provider exact match (claude-opus-5-5) still wins
        let skd = CustomAPIProvider(id: "skd", name: "SKD", protocolKind: .anthropic, baseURL: "https://relay.example.com", apiKey: "k", defaultModel: "claude-opus-5-5", enabled: true)
        let cfg = ProxyConfig(defaultTargetId: ProxyConfig.codexTargetId, antigravityEnabled: true, codexEnabled: true, providers: [skd])
        #expect(cfg.resolveRoute(for: "claude-sonnet-5-5").targetId == ProxyConfig.antigravityTargetId)
        #expect(cfg.resolveRoute(for: "claude-opus-5-5").targetId == "skd")
    }

    // MARK: - 11. Claude Code Effort Slider Propagation & Multi-Model SKD Routing

    @Test("Effort extraction and translation for Antigravity, Codex, OpenAI, and multi-model SKD catalog")
    func effortPropagationAndMultiModelSKD() {
        // 1. Effort extraction priority
        #expect(ProxyTranslators.extractRequestedEffort(from: ["output_config": ["effort": "xhigh"]]) == "xhigh")
        #expect(ProxyTranslators.extractRequestedEffort(from: [
            "output_config": ["effort": "low"],
            "messages": [["role": "user", "content": "hi", "output_config": ["effort": "medium"]]]
        ]) == "medium")
        #expect(ProxyTranslators.extractRequestedEffort(from: [
            "output_config": ["effort": "high"],
            "thinking": ["type": "disabled"]
        ]) == "none")
        #expect(ProxyTranslators.extractRequestedEffort(from: [
            "thinking": ["type": "enabled", "budget_tokens": 2048]
        ]) == "low")
        #expect(ProxyTranslators.extractRequestedEffort(from: ["reasoning_effort": "medium"]) == "medium")

        // 2. Antigravity model suffix mapping + clean IDs (`ag/` prefix & suffix-free Gemini) + per-family xhigh clamping
        #expect(ProxyTranslators.resolveAntigravityModel("gemini-4-neon", effort: nil) == "gemini-4-neon-high")
        #expect(ProxyTranslators.resolveAntigravityModel("gemini-4-neon", effort: "low") == "gemini-4-neon-low")
        #expect(ProxyTranslators.resolveAntigravityModel("gemini-4-neon", effort: "medium") == "gemini-4-neon-medium")
        #expect(ProxyTranslators.resolveAntigravityModel("gemini-4-neon", effort: "xhigh") == "gemini-4-neon-xhigh")
        #expect(ProxyTranslators.resolveAntigravityModel("gemini-4-neon", effort: "max") == "gemini-4-neon-xhigh")
        #expect(ProxyTranslators.resolveAntigravityModel("gemini-4-hydrogen", effort: "xhigh") == "gemini-4-hydrogen-xhigh")
        #expect(ProxyTranslators.resolveAntigravityModel("gemini-4-carbon", effort: "xhigh") == "gemini-4-carbon-high")
        #expect(ProxyTranslators.resolveAntigravityModel("ag/claude-opus-5-5", effort: nil) == "claude-opus-5-5-high")
        #expect(ProxyTranslators.resolveAntigravityModel("ag/claude-opus-5-5", effort: "xhigh") == "claude-opus-5-5-high")
        #expect(ProxyTranslators.resolveAntigravityModel("ag/claude-sonnet-5-5", effort: "medium") == "claude-sonnet-5-5-medium")
        #expect(ProxyTranslators.resolveAntigravityModel("ag/claude-sonnet-5-5", effort: "none") == "claude-sonnet-5-5-low")
        // Legacy suffixed IDs still work identically
        #expect(ProxyTranslators.resolveAntigravityModel("gemini-4-neon-high", effort: "low") == "gemini-4-neon-low")
        #expect(ProxyTranslators.resolveAntigravityModel("claude-sonnet-5-5-high", effort: "medium") == "claude-sonnet-5-5-medium")
        #expect(ProxyTranslators.resolveAntigravityModel("gemini-3-flash", effort: "low") == "gemini-3-flash")
        #expect(ProxyTranslators.resolveAntigravityModel("gemini-4-hydrogen-low", effort: nil) == "gemini-4-hydrogen-low")

        // 3. Codex Responses API reasoning.effort mapping & clamping
        let codexHigh = CodexTranslators.anthropicToCodexResponses([
            "model": "gpt-6.2-sol",
            "output_config": ["effort": "xhigh"],
            "messages": [["role": "user", "content": "hi"]]
        ], resolvedModel: "gpt-6.2-sol")
        let reasoning62 = codexHigh["reasoning"] as? [String: Any]
        #expect((reasoning62?["effort"] as? String) == "xhigh")
        #expect(reasoning62?["summary"] == nil)

        #expect(CodexTranslators.resolveReasoningEffort("max", model: "gpt-6.2-sol") == "max")
        #expect(CodexTranslators.resolveReasoningEffort("max", model: "gpt-5.4") == "xhigh")
        #expect(CodexTranslators.resolveReasoningEffort("none", model: "gpt-6.2-astra") == "low")

        // 4. OpenAI cross-protocol forwards reasoning_effort for non-DeepSeek only
        let orReq = ProxyTranslators.anthropicRequestToOpenAI([
            "output_config": ["effort": "medium"],
            "messages": [["role": "user", "content": "hi"]]
        ], model: "openai/o3-mini", stream: false)
        #expect((orReq["reasoning_effort"] as? String) == "medium")
        let dsReq = ProxyTranslators.anthropicRequestToOpenAI([
            "output_config": ["effort": "medium"],
            "messages": [["role": "user", "content": "hi"]]
        ], model: "deepseek-v4-pro", stream: false)
        #expect(dsReq["reasoning_effort"] == nil)

        // 5. Catalog behavesAs & SKD Opus + Sonnet coexistence with Antigravity
        let skd = CustomAPIProvider(
            id: "skd-1",
            name: "SKD API #1",
            protocolKind: .anthropic,
            baseURL: "https://relay.example.com",
            apiKey: "k",
            defaultModel: "claude-opus-5-5",
            models: ["claude-sonnet-5-5"],
            enabled: true
        )
        let cfg = ProxyConfig(antigravityEnabled: true, codexEnabled: true, providers: [skd])
        let cat = cfg.catalogModels()
        #expect(cat.first(where: { $0.id == "gemini-4-hydrogen" })?.behavesAs == "claude-opus-4-8")
        #expect(cat.first(where: { $0.id == "ag/claude-opus-5-5" })?.behavesAs == "claude-opus-4-6")
        #expect(cat.first(where: { $0.id == "ag/claude-sonnet-5-5" })?.behavesAs == "claude-sonnet-4-6")
        #expect(cat.first(where: { $0.id == "gpt-6.2-astra" })?.behavesAs == "claude-opus-4-8")
        #expect(cat.first(where: { $0.id == "gemini-3-flash" })?.behavesAs == "claude-haiku-4-5")
        let skdSonnet = cat.first(where: { $0.id == "claude-sonnet-5-5" })
        #expect(skdSonnet?.name == "Claude Sonnet 5.5")
        #expect(skdSonnet?.providerLabel == "SKD API #1")
        #expect(skdSonnet?.behavesAs == "claude-sonnet-5-5")

        // Exact routes without collision between SKD and Antigravity
        #expect(cfg.resolveRoute(for: "claude-opus-5-5").targetId == "skd-1")
        #expect(cfg.resolveRoute(for: "claude-sonnet-5-5").targetId == "skd-1")
        #expect(cfg.resolveRoute(for: "ag/claude-opus-5-5").targetId == ProxyConfig.antigravityTargetId)
        #expect(cfg.resolveRoute(for: "ag/claude-sonnet-5-5").targetId == ProxyConfig.antigravityTargetId)
        #expect(cfg.resolveRoute(for: "claude-opus-5-5-high").targetId == ProxyConfig.antigravityTargetId)
        #expect(cfg.resolveRoute(for: "claude-sonnet-5-5-high").targetId == ProxyConfig.antigravityTargetId)
    }

    // MARK: - 12. Usage Statistics Store, Event Parsing & Analytics

    @Test("UsageEvent parses Antigravity, Codex, and custom provider logs with effort and cache telemetry")
    func usageEventParsingAndStorePersistence() throws {
        let now = Date(timeIntervalSince1970: 1_800_000_000)

        let agLog = ProxyRequestLog(
            timestamp: now,
            method: "POST",
            path: "/v1/messages",
            requestedModel: "gemini-4-neon",
            resolvedModel: "gemini-4-neon-xhigh",
            routeLabel: "user@example.com",
            statusCode: 200,
            durationMs: 1450,
            ttftMs: 320,
            inputTokens: 4000,
            outputTokens: 600,
            cacheReadTokens: 2400,
            cacheWriteTokens: 150
        )
        let agEv = UsageEvent.from(log: agLog)
        #expect(agEv.provider == "Antigravity")
        #expect(agEv.account == "user@example.com")
        #expect(agEv.baseModel == "gemini-4-neon")
        #expect(agEv.effort == "xhigh")
        #expect(agEv.displayModelName == "Gemini 4 Neon")
        #expect(agEv.cacheReadTokens == 2400)
        #expect(agEv.totalTokens == 4600)

        let codexLog = ProxyRequestLog(
            timestamp: now,
            method: "POST",
            path: "/v1/messages",
            requestedModel: "gpt-6.2-sol",
            resolvedModel: "gpt-6.2-sol (high)",
            routeLabel: "Codex (codex@example.com)",
            statusCode: 200,
            durationMs: 2100,
            ttftMs: 410,
            inputTokens: 2000,
            outputTokens: 500
        )
        let codexEv = UsageEvent.from(log: codexLog)
        #expect(codexEv.provider == "Codex")
        #expect(codexEv.account == "codex@example.com")
        #expect(codexEv.baseModel == "gpt-6.2-sol")
        #expect(codexEv.effort == "high")

        let skdLog = ProxyRequestLog(
            timestamp: now,
            method: "POST",
            path: "/v1/messages",
            requestedModel: "claude-sonnet-5-5",
            resolvedModel: "claude-sonnet-5-5 (medium)",
            routeLabel: "SKD API #1",
            statusCode: 200,
            durationMs: 980,
            ttftMs: 240,
            inputTokens: 12000,
            outputTokens: 900,
            cacheReadTokens: 10000
        )
        let skdEv = UsageEvent.from(log: skdLog)
        #expect(skdEv.provider == "SKD API #1")
        #expect(skdEv.account == nil)
        #expect(skdEv.baseModel == "claude-sonnet-5-5")
        #expect(skdEv.effort == "medium")

        // Persistence, 0o600 permissions, 90-day retention pruning, CSV & JSON export
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("openag-stats-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        let fileURL = tmp.appendingPathComponent("usage_stats.json")
        let store = UsageStatsStore(fileURL: fileURL)

        let ancientEv = UsageEvent(
            timestamp: Int64(now.timeIntervalSince1970) - Int64(120 * 86_400),
            model: "gemini-3-flash",
            provider: "Antigravity",
            statusCode: 200,
            durationMs: 400,
            inputTokens: 100,
            outputTokens: 20
        )
        let errEv = UsageEvent(
            timestamp: Int64(now.timeIntervalSince1970) - 3600,
            model: "claude-opus-5-5-high",
            provider: "Antigravity",
            account: "user@example.com",
            statusCode: 429,
            durationMs: 500,
            error: "Rate limit, \"retry\" later"
        )

        let saved = try store.save(UsageStatsDatabase(events: [ancientEv, agEv, codexEv, skdEv, errEv]), now: now)
        #expect(saved.events.count == 4) // ancientEv pruned (>90d)
        let loaded = store.load()
        #expect(loaded.events.count == 4)

        let attrs = try FileManager.default.attributesOfItem(atPath: fileURL.path)
        let posix = (attrs[.posixPermissions] as? NSNumber)?.intValue ?? 0
        #expect((posix & 0o777) == 0o600)

        let csv = UsageStatsStore.exportCSV(events: loaded.events)
        #expect(csv.contains("timestamp_iso,provider,account"))
        #expect(csv.contains("\"Rate limit, \"\"retry\"\" later\""))

        let jsonBytes = try UsageStatsStore.exportJSON(events: loaded.events)
        let decoded = try JSONDecoder().decode(UsageStatsDatabase.self, from: jsonBytes)
        #expect(decoded.events.count == 4)

        try store.clear()
        #expect(store.load().events.isEmpty)
    }

    @Test("UsageAnalytics computes KPIs, cache hit rate, time buckets, breakdowns, and formatting")
    func usageAnalyticsComputation() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let nowSec = Int64(now.timeIntervalSince1970)

        let events: [UsageEvent] = [
            UsageEvent(timestamp: nowSec - 1200, model: "gemini-4-neon-high", provider: "Antigravity", account: "a@example.com", statusCode: 200, durationMs: 1000, ttftMs: 200, inputTokens: 10_000, outputTokens: 1_000, cacheReadTokens: 6_000),
            UsageEvent(timestamp: nowSec - 7200, model: "gpt-6.2-sol (xhigh)", provider: "Codex", account: "c@example.com", statusCode: 200, durationMs: 2000, ttftMs: 400, inputTokens: 5_000, outputTokens: 2_000, cacheReadTokens: 2_000),
            UsageEvent(timestamp: nowSec - 90_000, model: "claude-opus-5-5-medium", provider: "Antigravity", account: "b@example.com", statusCode: 499, durationMs: 800, ttftMs: nil, inputTokens: 0, outputTokens: 0),
            UsageEvent(timestamp: nowSec - 180_000, model: "deepseek-v4-pro", provider: "DeepSeek", account: nil, statusCode: 502, durationMs: 3000, ttftMs: nil, inputTokens: 0, outputTokens: 0, error: "Upstream 502"),
            UsageEvent(timestamp: nowSec - 10 * 86_400, model: "gemini-3-flash", provider: "Antigravity", account: "a@example.com", statusCode: 200, durationMs: 500, ttftMs: 150, inputTokens: 1_000, outputTokens: 500)
        ]

        // 24H range includes only the first 2 events
        let snap24 = UsageAnalytics.compute(events: events, range: .day24h, now: now, calendar: cal)
        #expect(snap24.filteredEventsCount == 2)
        #expect(snap24.timeBuckets.count == 24)
        #expect(snap24.summary.totalTokens == 18_000)
        #expect(snap24.summary.totalCacheReadTokens == 8_000)
        #expect(abs(snap24.summary.cacheHitRate - (8_000.0 / 15_000.0)) < 0.0001)
        #expect(snap24.summary.avgTTFTMs == 300)
        #expect(snap24.summary.successRate == 1.0)

        // 7D range includes first 4 events (2 OK, 1 cancelled 499, 1 error 502)
        let snap7 = UsageAnalytics.compute(events: events, range: .week7d, now: now, calendar: cal)
        #expect(snap7.filteredEventsCount == 4)
        #expect(snap7.timeBuckets.count == 7)
        #expect(snap7.summary.successfulRequests == 2)
        #expect(snap7.summary.cancelledRequests == 1)
        #expect(snap7.summary.errorRequests == 1)
        #expect(abs(snap7.summary.successRate - (2.0 / 3.0)) < 0.0001)
        #expect(snap7.providers.first?.name == "Antigravity")
        #expect(snap7.efforts.map(\.level) == ["medium", "high", "xhigh"])
        #expect(snap7.accounts.count == 3)
        #expect(snap7.hourlyProfile.count == 24)

        // All range includes all 5 events
        let snapAll = UsageAnalytics.compute(events: events, range: .all, now: now, calendar: cal)
        #expect(snapAll.filteredEventsCount == 5)
        #expect(snapAll.summary.totalTokens == 19_500)

        // Formatting helpers
        #expect(UsageAnalytics.formatCompactNumber(850) == "850")
        #expect(UsageAnalytics.formatCompactNumber(12_400) == "12.4K")
        #expect(UsageAnalytics.formatCompactNumber(1_850_000) == "1.85M")
        #expect(UsageAnalytics.formatDurationMs(340) == "340ms")
        #expect(UsageAnalytics.formatDurationMs(1460) == "1.5s")
        #expect(UsageAnalytics.formatDurationMs(72_000) == "1m 12s")
        #expect(UsageAnalytics.formatPercent(0.984) == "98.4%")
    }

    @Test("LocalProxyServer captures cached_tokens telemetry from upstream usage payloads")
    func localProxyCapturesCachedTokens() async throws {
        let upstream = MockOpenAIUpstreamServer()
        let upPort = try upstream.start()
        defer { upstream.stop() }

        let prov = CustomAPIProvider(
            id: "mock-cache",
            name: "MockCache",
            protocolKind: .openai,
            baseURL: "http://127.0.0.1:\(upPort)",
            apiKey: "sk-mock",
            defaultModel: "mock-cached",
            models: ["mock-cached"],
            enabled: true
        )
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        let proxy = LocalProxyServer(config: ProxyConfig(port: 0, defaultTargetId: prov.id, antigravityEnabled: false, codexEnabled: false, providers: [prov]), codexStore: try pool(dir))
        let logBox = LogRecorder()
        proxy.onRequestLog = { logBox.append($0) }
        try proxy.start(port: 0)
        defer { proxy.stop() }

        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(proxy.activePort)/v1/messages")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("{\"model\":\"mock-cached\",\"stream\":true,\"max_tokens\":32,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}".utf8)
        let (_, resp) = try await URLSession.shared.data(for: req)
        #expect((resp as? HTTPURLResponse)?.statusCode == 200)

        try await Task.sleep(nanoseconds: 100_000_000)
        let log = try #require(logBox.last)
        #expect(log.inputTokens == 1000)
        #expect(log.outputTokens == 80)
        #expect(log.cacheReadTokens == 750)
        #expect(log.reasoningTokens == 42)
        #expect(log.isStream == true)

        // Also verify OpenAI->OpenAI passthrough auto-injects stream_options.include_usage
        var oaiReq = URLRequest(url: URL(string: "http://127.0.0.1:\(proxy.activePort)/v1/chat/completions")!)
        oaiReq.httpMethod = "POST"
        oaiReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
        oaiReq.httpBody = Data("{\"model\":\"mock-cached\",\"stream\":true,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}".utf8)
        let (_, oaiResp) = try await URLSession.shared.data(for: oaiReq)
        #expect((oaiResp as? HTTPURLResponse)?.statusCode == 200)
        try await Task.sleep(nanoseconds: 100_000_000)
        let oaiLog = try #require(logBox.last)
        #expect(oaiLog.path == "/v1/chat/completions")
        #expect(oaiLog.inputTokens == 1000)
        #expect(oaiLog.cacheReadTokens == 750)
        #expect(oaiLog.reasoningTokens == 42)
    }

    @Test("UsageTracker accurately accounts Anthropic cache/message_delta, Gemini thoughtsTokenCount, DeepSeek cache, Codex reasoning, and ping-safe TTFT")
    func usageTrackerExactAccountingAcrossAllProviders() throws {
        // 1. Anthropic SSE: message_start with cache + trailing message_delta with input_tokens: 0 must NOT clobber inputTokens
        var anth = LocalProxyServer.UsageTracker()
        anth.absorbDict(["type": "ping"], detectFirstToken: true)
        #expect(anth.firstTokenAt == nil && anth.firstResponseAt == nil)
        anth.absorbDict([
            "type": "message_start",
            "message": [
                "usage": [
                    "input_tokens": 12,
                    "cache_read_input_tokens": 85_000,
                    "cache_creation_input_tokens": 3_900,
                    "output_tokens": 1
                ]
            ]
        ], detectFirstToken: true)
        #expect(anth.firstTokenAt == nil && anth.firstResponseAt != nil)
        anth.absorbDict(["type": "content_block_delta", "delta": ["type": "text_delta", "text": "Hi"]], detectFirstToken: true)
        #expect(anth.firstTokenAt != nil)
        anth.absorbDict([
            "type": "message_delta",
            "usage": ["input_tokens": 0, "output_tokens": 2136]
        ], detectFirstToken: true)
        #expect(anth.inputTokens == 88_912)
        #expect(anth.cacheReadTokens == 85_000)
        #expect(anth.cacheWriteTokens == 3_900)
        #expect(anth.outputTokens == 2136)

        // 2. Gemini / Antigravity: separate thoughtsTokenCount (candidates + thoughts + prompt == total)
        var gemSeparate = LocalProxyServer.UsageTracker()
        gemSeparate.absorbDict([
            "response": [
                "usageMetadata": [
                    "promptTokenCount": 1200,
                    "candidatesTokenCount": 80,
                    "thoughtsTokenCount": 1500,
                    "cachedContentTokenCount": 900,
                    "totalTokenCount": 2780
                ]
            ]
        ])
        #expect(gemSeparate.inputTokens == 1200)
        #expect(gemSeparate.outputTokens == 1580)
        #expect(gemSeparate.reasoningTokens == 1500)
        #expect(gemSeparate.cacheReadTokens == 900)

        // 3. Gemini variant where candidatesTokenCount already includes thoughts (prompt + candidates == total)
        var gemMerged = LocalProxyServer.UsageTracker()
        gemMerged.absorbDict([
            "response": [
                "usageMetadata": [
                    "promptTokenCount": 1200,
                    "candidatesTokenCount": 1580,
                    "thoughtsTokenCount": 1500,
                    "totalTokenCount": 2780
                ]
            ]
        ])
        #expect(gemMerged.outputTokens == 1580)
        #expect(gemMerged.reasoningTokens == 1500)

        // 4. DeepSeek native cache hit + reasoning_tokens
        var ds = LocalProxyServer.UsageTracker()
        ds.absorbDict([
            "usage": [
                "prompt_tokens": 12_000,
                "completion_tokens": 800,
                "prompt_cache_hit_tokens": 10_000,
                "prompt_cache_miss_tokens": 2_000,
                "completion_tokens_details": ["reasoning_tokens": 550]
            ]
        ])
        #expect(ds.inputTokens == 12_000)
        #expect(ds.cacheReadTokens == 10_000)
        #expect(ds.outputTokens == 800)
        #expect(ds.reasoningTokens == 550)

        // 5. Codex Responses API cached_tokens + reasoning_tokens + response.created does NOT trigger TTFT
        var codex = LocalProxyServer.UsageTracker()
        codex.absorbDict(["type": "response.created", "response": ["id": "r1"]], detectFirstToken: true)
        #expect(codex.firstTokenAt == nil && codex.firstResponseAt != nil)
        codex.absorbDict(["type": "response.output_text.delta", "delta": "ok"], detectFirstToken: true)
        #expect(codex.firstTokenAt != nil)
        codex.absorbDict([
            "type": "response.completed",
            "response": [
                "usage": [
                    "input_tokens": 5000,
                    "output_tokens": 1200,
                    "input_tokens_details": ["cached_tokens": 3200],
                    "output_tokens_details": ["reasoning_tokens": 900]
                ]
            ]
        ])
        #expect(codex.inputTokens == 5000)
        #expect(codex.cacheReadTokens == 3200)
        #expect(codex.outputTokens == 1200)
        #expect(codex.reasoningTokens == 900)

        // 6. Legacy UsageEvent JSON decoding (without reasoningTokens/endpoint/isStream) + Token conservation + Weighted TPS + Provider filter
        let legacyJSON = Data("""
        {"id":"11111111-1111-1111-1111-111111111111","timestamp":1800000000,"model":"claude-opus-5-5 (xhigh)","baseModel":"claude-opus-5-5","effort":"xhigh","provider":"SKD API #1","statusCode":200,"durationMs":12000,"ttftMs":2000,"inputTokens":100000,"outputTokens":1000,"cacheReadTokens":95000,"cacheWriteTokens":4000}
        """.utf8)
        let decoded = try JSONDecoder().decode(UsageEvent.self, from: legacyJSON)
        #expect(decoded.reasoningTokens == 0)
        #expect(decoded.uncachedInputTokens == 1000)
        #expect(decoded.uncachedInputTokens + decoded.cacheReadTokens + decoded.cacheWriteTokens + decoded.visibleOutputTokens + decoded.reasoningTokens == decoded.totalTokens)
        #expect(abs((decoded.tokensPerSecond ?? 0) - 100.0) < 0.01)

        let second = UsageEvent(
            timestamp: 1_800_000_010,
            model: "gemini-4-neon-high",
            provider: "Antigravity",
            statusCode: 200,
            durationMs: 6000,
            ttftMs: 1000,
            inputTokens: 10_000,
            outputTokens: 500,
            cacheReadTokens: 6_000,
            reasoningTokens: 300,
            endpoint: "anthropic",
            isStream: true
        )
        let filteredSnap = UsageAnalytics.compute(
            events: [decoded, second],
            range: .all,
            providerFilter: "Antigravity",
            now: Date(timeIntervalSince1970: 1_800_000_100)
        )
        #expect(filteredSnap.availableProviders == ["Antigravity", "SKD API #1"])
        #expect(filteredSnap.filteredEventsCount == 1)
        #expect(filteredSnap.summary.totalReasoningTokens == 300)
        #expect(filteredSnap.summary.totalVisibleOutputTokens == 200)
        #expect(abs((filteredSnap.summary.avgTokensPerSec ?? 0) - 100.0) < 0.01)
    }

    @Test("AccountRotation strictly excludes Trial/Free accounts lacking gemini-4-neon, carbon, or claude while keeping them for hydrogen/flash")
    func accountRotationStrictModelEligibility() async throws {
        let pro = ManagedAccount(
            id: "pro-1",
            email: "pro@example.com",
            token: OAuthTokenData(accessToken: "a", refreshToken: "rt-pro"),
            quota: AccountQuota(
                models: [
                    ModelQuota(name: "gemini-4-neon", percentage: 90, resetTime: ""),
                    ModelQuota(name: "gemini-4-carbon", percentage: 90, resetTime: ""),
                    ModelQuota(name: "gemini-4-hydrogen", percentage: 90, resetTime: ""),
                    ModelQuota(name: "claude-opus-5-5", percentage: 100, resetTime: ""),
                    ModelQuota(name: "gemini-3-flash", percentage: 90, resetTime: "")
                ],
                quotaGroups: [
                    QuotaGroup(displayName: "Gemini Models", buckets: [QuotaBucket(bucketId: "5h", window: "5h", remainingFraction: 0.9, resetTime: "")]),
                    QuotaGroup(displayName: "Claude and GPT models", buckets: [QuotaBucket(bucketId: "5h", window: "5h", remainingFraction: 1.0, resetTime: "")])
                ],
                subscriptionTier: "g1-pro-tier",
                isTrial: false
            )
        )
        let trial = ManagedAccount(
            id: "trial-1",
            email: "trial@example.com",
            token: OAuthTokenData(accessToken: "b", refreshToken: "rt-trial"),
            quota: AccountQuota(
                models: [
                    ModelQuota(name: "gemini-4-hydrogen", percentage: 100, resetTime: ""),
                    ModelQuota(name: "gemini-3-flash", percentage: 100, resetTime: "")
                ],
                quotaGroups: [
                    QuotaGroup(displayName: "Gemini Models", buckets: [QuotaBucket(bucketId: "5h", window: "5h", remainingFraction: 1.0, resetTime: "")])
                ],
                subscriptionTier: "g1-pro-tier",
                isTrial: true
            )
        )
        let trialNoModels = ManagedAccount(
            id: "trial-2",
            email: "trial2@example.com",
            token: OAuthTokenData(accessToken: "c", refreshToken: "rt-trial2"),
            quota: AccountQuota(models: [], quotaGroups: [], subscriptionTier: "g1-pro-tier", isTrial: true)
        )

        let pool = [trial, trialNoModels, pro]
        #expect(AccountRotation.rankedHealthyAccounts(pool, modelHint: "gemini-4-neon-xhigh").map(\.id) == ["pro-1"])
        #expect(AccountRotation.rankedHealthyAccounts(pool, modelHint: "gemini-4-carbon-high").map(\.id) == ["pro-1"])
        #expect(AccountRotation.rankedHealthyAccounts(pool, modelHint: "claude-opus-5-5-high").map(\.id) == ["pro-1"])
        #expect(AccountRotation.rankedHealthyAccounts(pool, modelHint: "ag/claude-opus-5-5").map(\.id) == ["pro-1"])

        // Hydrogen and Flash remain eligible on Trial accounts too (with Pro ranked first)
        let hydro = AccountRotation.rankedHealthyAccounts(pool, modelHint: "gemini-4-hydrogen-high").map(\.id)
        #expect(hydro.first == "pro-1")
        #expect(hydro.contains("trial-1"))
        #expect(hydro.contains("trial-2"))

        // Proxy with ONLY Trial accounts must return 503 (never fall through to 404 from a trial account)
        let cfg = ProxyConfig(port: 0, requireAuth: false, antigravityEnabled: true, codexEnabled: false)
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        let server = LocalProxyServer(config: cfg, accounts: [trial, trialNoModels], codexStore: try self.pool(dir),
                                      antigravityEndpoint: URL(string: "http://127.0.0.1:0")!) { _ in throw URLError(.cancelled) }
        try server.start(port: 0)
        defer { server.stop() }
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(server.activePort)/v1/messages")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("{\"model\":\"gemini-4-neon\",\"max_tokens\":16,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}".utf8)
        let (data, resp) = try await URLSession.shared.data(for: req)
        #expect((resp as? HTTPURLResponse)?.statusCode == 503)
        let txt = String(data: data, encoding: .utf8) ?? ""
        #expect(txt.contains("gemini-4-neon"))
    }

    @Test("Disabled accounts are excluded from Smart Rotate, Proxy Pool, and survive background quota refreshes")
    func accountDisableExclusiveAndRefreshPreservation() async throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("openag-disable-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        let store = AccountStore(fileURL: tmp.appendingPathComponent("accounts.json"))
        let a1 = ManagedAccount(
            id: "a1",
            email: "first@example.com",
            token: OAuthTokenData(accessToken: "t1", refreshToken: "rt-1"),
            quota: AccountQuota(
                models: [ModelQuota(name: "gemini-4-neon", percentage: 100, resetTime: "")],
                quotaGroups: [QuotaGroup(displayName: "Gemini", buckets: [QuotaBucket(bucketId: "5h", window: "5h", remainingFraction: 1.0, resetTime: "")])],
                subscriptionTier: "g1-pro-tier",
                isTrial: false
            )
        )
        let a2 = ManagedAccount(
            id: "a2",
            email: "second@example.com",
            token: OAuthTokenData(accessToken: "t2", refreshToken: "rt-2"),
            quota: AccountQuota(
                models: [ModelQuota(name: "gemini-4-neon", percentage: 80, resetTime: "")],
                quotaGroups: [QuotaGroup(displayName: "Gemini", buckets: [QuotaBucket(bucketId: "5h", window: "5h", remainingFraction: 0.8, resetTime: "")])],
                subscriptionTier: "g1-pro-tier",
                isTrial: false
            )
        )
        try store.upsertMany([a1, a2])

        // 1. Disable a1 -> Smart Rotate & Proxy Pool must pick ONLY a2
        var db = try store.setDisabled(id: "a1", disabled: true)
        #expect(db.accounts.first(where: { $0.id == "a1" })?.isDisabled == true)
        #expect(AccountRotation.rankedHealthyAccounts(db.accounts, modelHint: "gemini-4-neon-high").map(\.id) == ["a2"])
        #expect(AccountRotation.pickNextForRotation(accounts: db.accounts, currentRefreshToken: nil)?.id == "a2")

        // 2. Background quota refresh (mergeExisting) MUST preserve disabled=true on a1
        var refreshedA1 = a1
        let newerTs = (a1.quota?.lastUpdated ?? 0) + 60
        refreshedA1.quota?.lastUpdated = newerTs
        db = try store.mergeExisting([refreshedA1])
        #expect(db.accounts.first(where: { $0.id == "a1" })?.isDisabled == true)
        #expect(db.accounts.first(where: { $0.id == "a1" })?.quota?.lastUpdated == newerTs)

        // 3. Exclusive mode ("Use Only This Account") enables a1 and pauses a2
        db = try store.setExclusiveEnabled(id: "a1")
        #expect(AccountRotation.rankedHealthyAccounts(db.accounts).map(\.id) == ["a1"])
        #expect(db.accounts.first(where: { $0.id == "a2" })?.isDisabled == true)

        // 4. All accounts disabled -> LocalProxyServer returns 503 mentioning disabled
        db = try store.setDisabled(id: "a1", disabled: true)
        let server = LocalProxyServer(config: ProxyConfig(port: 0, requireAuth: false, antigravityEnabled: true, codexEnabled: false),
                                      accounts: db.accounts, codexStore: try pool(tmp),
                                      antigravityEndpoint: URL(string: "http://127.0.0.1:0")!) { _ in throw URLError(.cancelled) }
        try server.start(port: 0)
        defer { server.stop() }
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(server.activePort)/v1/messages")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data("{\"model\":\"gemini-4-neon\",\"max_tokens\":16,\"messages\":[{\"role\":\"user\",\"content\":\"hi\"}]}".utf8)
        let (data, resp) = try await URLSession.shared.data(for: req)
        #expect((resp as? HTTPURLResponse)?.statusCode == 503)
        #expect((String(data: data, encoding: .utf8) ?? "").contains("disabled"))

        // 5. Enable All restores both accounts
        db = try store.enableAllAccounts()
        #expect(AccountRotation.rankedHealthyAccounts(db.accounts).map(\.id) == ["a1", "a2"])
    }

    @Test("AntigravityCLIStatsReader parses SQLite gen_metadata & step timestamps with exact tokens, cache, thinking, TTFT, and error status")
    func antigravityCLIStatsReaderParsesSQLiteProtobuf() throws {
        func encodeVarint(_ v: UInt64) -> Data {
            var n = v
            var out = Data()
            while true {
                var byte = UInt8(n & 0x7F)
                n >>= 7
                if n != 0 { byte |= 0x80 }
                out.append(byte)
                if n == 0 { break }
            }
            return out
        }
        func pbVarint(_ field: Int, _ val: UInt64) -> Data {
            encodeVarint(UInt64((field << 3) | 0)) + encodeVarint(val)
        }
        func pbBytes(_ field: Int, _ bytes: Data) -> Data {
            encodeVarint(UInt64((field << 3) | 2)) + encodeVarint(UInt64(bytes.count)) + bytes
        }
        func pbString(_ field: Int, _ s: String) -> Data {
            pbBytes(field, Data(s.utf8))
        }
        func pbDuration(sec: UInt64, nanos: UInt64) -> Data {
            pbVarint(1, sec) + pbVarint(2, nanos)
        }
        func pbMapEntry(_ k: String, _ v: String) -> Data {
            pbString(1, k) + pbString(2, v)
        }

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("openag-cli-stats-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        let dbURL = tmp.appendingPathComponent("conv-1.db")
        var db: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        let ddl = """
        CREATE TABLE steps (idx INTEGER PRIMARY KEY, metadata BLOB);
        CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB, size INTEGER DEFAULT 0);
        """
        #expect(sqlite3_exec(db, ddl, nil, nil, nil) == SQLITE_OK)

        let fixedTs: UInt64 = 1_796_747_150
        let stepMeta1 = pbBytes(7, pbVarint(1, fixedTs)) + pbString(35, "resp_neon_1")
        let stepMeta2 = pbBytes(7, pbVarint(1, fixedTs + 15)) + pbString(35, "resp_cancel_2")

        func insertBlob(_ sql: String, idx: Int, blob: Data) {
            var stmt: OpaquePointer?
            #expect(sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK)
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, Int64(idx))
            _ = blob.withUnsafeBytes { raw in
                sqlite3_bind_blob(stmt, 2, raw.baseAddress, Int32(blob.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            #expect(sqlite3_step(stmt) == SQLITE_DONE)
        }

        insertBlob("INSERT INTO steps(idx, metadata) VALUES (?, ?)", idx: 1, blob: stepMeta1)
        insertBlob("INSERT INTO steps(idx, metadata) VALUES (?, ?)", idx: 3, blob: stepMeta2)

        // Row 0: Gemini 4 Neon (XHigh) — fresh 5416 + cacheRead 10063 = 15479 input, output 197 (106 thinking + 91 visible), TTFT 4577ms, stream 2540ms
        let usage0 = pbVarint(1, 1535) + pbVarint(2, 5416) + pbVarint(3, 197) + pbVarint(5, 10063) + pbString(7, "resp_neon_1") + pbVarint(9, 106) + pbVarint(10, 91)
        let f1_0 = pbBytes(4, usage0)
            + pbBytes(11, pbDuration(sec: 4, nanos: 577_000_000))
            + pbBytes(12, pbDuration(sec: 2, nanos: 540_000_000))
            + pbString(19, "gemini-4-neon")
            + pbBytes(20, pbMapEntry("trajectory_source", "CORTEX_TRAJECTORY_SOURCE_CLI"))
            + pbString(21, "Gemini 4 Neon (XHigh)")
        let gen0 = pbBytes(1, f1_0) + pbBytes(2, encodeVarint(1))
        insertBlob("INSERT INTO gen_metadata(idx, data) VALUES (?, ?)", idx: 0, blob: gen0)

        // Row 1: Cancelled turn while thinking
        let usage1 = pbVarint(2, 2000) + pbVarint(3, 400) + pbVarint(5, 15000) + pbString(7, "resp_cancel_2") + pbVarint(9, 400)
        let f1_1 = pbBytes(4, usage1)
            + pbBytes(11, pbDuration(sec: 3, nanos: 100_000_000))
            + pbBytes(12, pbDuration(sec: 1, nanos: 200_000_000))
            + pbString(19, "gemini-4-hydrogen-tiered-high")
            + pbString(21, "Gemini 4 Hydrogen (High)")
        let gen1 = pbBytes(1, f1_1) + pbBytes(2, encodeVarint(3)) + pbString(5, "context canceled")
        insertBlob("INSERT INTO gen_metadata(idx, data) VALUES (?, ?)", idx: 1, blob: gen1)

        let reader = AntigravityCLIStatsReader(sources: [
            .init(url: tmp, providerLabel: "agy CLI", endpointTag: "agy-cli")
        ])
        let now = Date(timeIntervalSince1970: TimeInterval(fixedTs + 100))
        let events = reader.loadEvents(now: now)
        #expect(events.count == 2)

        let first = events[0]
        #expect(first.provider == "agy CLI")
        #expect(first.endpoint == "agy-cli")
        #expect(first.baseModel == "gemini-4-neon")
        #expect(first.effort == "xhigh")
        #expect(first.timestamp == Int64(fixedTs))
        #expect(first.inputTokens == 15_479)
        #expect(first.uncachedInputTokens == 5_416)
        #expect(first.cacheReadTokens == 10_063)
        #expect(first.outputTokens == 197)
        #expect(first.reasoningTokens == 106)
        #expect(first.visibleOutputTokens == 91)
        #expect(first.ttftMs == 4_577)
        #expect(first.durationMs == 7_117)
        #expect(first.statusCode == 200)

        let second = events[1]
        #expect(second.baseModel == "gemini-4-hydrogen")
        #expect(second.effort == "high")
        #expect(second.statusCode == 499)
        #expect(second.isCancelled == true)
        #expect(second.timestamp == Int64(fixedTs + 15))
        #expect(second.reasoningTokens == 400)

        // Second cached load must return identical deterministic IDs
        let cachedAgain = reader.loadEvents(now: now)
        #expect(cachedAgain == events)

        // Analytics integrates agy-cli endpoint counts cleanly
        let snap = UsageAnalytics.compute(events: events, range: .day24h, now: now)
        #expect(snap.summary.agyCLIRequests == 2)
        #expect(snap.summary.totalReasoningTokens == 506)
    }

    @Test("StatsSnapshot computes recent events, buried errors, category success/thinking rates, and relative times")
    func statsSnapshotDetailMetrics() {
        let now = Date(timeIntervalSince1970: 1_796_800_000)
        let nowSec = Int64(now.timeIntervalSince1970)
        var events: [UsageEvent] = []

        // 2 older errors buried behind 30 newer successful events
        events.append(UsageEvent(
            timestamp: nowSec - 7200,
            model: "gemini-4-neon-xhigh",
            provider: "Antigravity",
            account: "trial@example.com",
            statusCode: 404,
            durationMs: 320,
            error: "NOT_FOUND"
        ))
        events.append(UsageEvent(
            timestamp: nowSec - 3600,
            model: "gemini-4-neon-xhigh",
            provider: "Antigravity",
            account: "pro@example.com",
            statusCode: 429,
            durationMs: 410,
            error: "RESOURCE_EXHAUSTED"
        ))

        // 1 cancelled turn (499) + 30 newer 200 OK turns
        events.append(UsageEvent(
            timestamp: nowSec - 1800,
            model: "gemini-4-neon",
            effort: "xhigh",
            provider: "agy CLI",
            statusCode: 499,
            durationMs: 1200,
            inputTokens: 5000,
            outputTokens: 300,
            cacheReadTokens: 4000,
            reasoningTokens: 300,
            endpoint: "agy-cli",
            error: "context canceled"
        ))

        for i in 0..<30 {
            events.append(UsageEvent(
                timestamp: nowSec - Int64((30 - i) * 30),
                model: "claude-opus-5-5-high",
                provider: "agy CLI",
                statusCode: 200,
                durationMs: 2500,
                ttftMs: 500,
                inputTokens: 10_000,
                outputTokens: 1_000,
                cacheReadTokens: 8_000,
                reasoningTokens: 400,
                endpoint: "agy-cli"
            ))
        }

        let snap = UsageAnalytics.compute(events: events, range: .day24h, now: now)
        #expect(snap.recentEvents.count == 25)
        #expect(snap.recentEvents.first?.timestamp == nowSec - 30)
        // Buried errors MUST still surface in recentErrors even though >25 newer OK events exist
        #expect(snap.recentErrors.count == 2)
        #expect(snap.recentErrors.first?.statusCode == 429)
        #expect(snap.recentErrors.last?.statusCode == 404)

        let agyStat = snap.providers.first { $0.name == "agy CLI" }
        #expect(agyStat != nil)
        #expect(agyStat?.requests == 31)
        #expect(agyStat?.successCount == 30)
        #expect(agyStat?.cancelledCount == 1)
        #expect(agyStat?.errorCount == 0)
        #expect(agyStat?.completedRequests == 30)
        #expect(agyStat?.successRate == 1.0)
        #expect((agyStat?.thinkingShare ?? 0) > 0.40)

        let agStat = snap.providers.first { $0.name == "Antigravity" }
        #expect(agStat?.successCount == 0)
        #expect(agStat?.errorCount == 2)
        #expect(agStat?.successRate == 0.0)

        // Relative time formatter checks
        #expect(UsageAnalytics.formatRelativeTime(timestamp: nowSec - 5, now: now) == "just now")
        #expect(UsageAnalytics.formatRelativeTime(timestamp: nowSec - 45, now: now) == "45s ago")
        #expect(UsageAnalytics.formatRelativeTime(timestamp: nowSec - 300, now: now) == "5m ago")
        #expect(UsageAnalytics.formatRelativeTime(timestamp: nowSec - 7200, now: now) == "2h ago")
        #expect(UsageAnalytics.formatRelativeTime(timestamp: nowSec - 3 * 86_400, now: now) == "3d ago")
    }

    @Test("TrayQuotaDisplayMode and ManagedAccount.trayQuotaText handle 5h, effective min, dual, weekly depletion, and errors")
    func trayQuotaFormatting() {
        let tok = OAuthTokenData(accessToken: "at", refreshToken: "1//rt")
        let activeQuota = AccountQuota(
            quotaGroups: [
                QuotaGroup(displayName: "Gemini Models", buckets: [
                    QuotaBucket(bucketId: "gemini-weekly", window: "weekly", remainingFraction: 0.67, resetTime: ""),
                    QuotaBucket(bucketId: "gemini-5h", window: "5h", remainingFraction: 0.84, resetTime: "")
                ]),
                QuotaGroup(displayName: "Claude and GPT models", buckets: [
                    QuotaBucket(bucketId: "3p-5h", window: "5h", remainingFraction: 0.99, resetTime: "")
                ])
            ],
            subscriptionTier: "PRO"
        )
        let acc = ManagedAccount(email: "user@example.com", token: tok, quota: activeQuota)
        #expect(acc.primaryWindowPercentages.window5h == 84)
        #expect(acc.primaryWindowPercentages.weekly7d == 67)
        #expect(acc.primaryWindowPercentages.effective == 67)
        #expect(acc.trayQuotaText(mode: .window5h) == "84%")
        #expect(acc.trayQuotaText(mode: .effective) == "67%")
        #expect(acc.trayQuotaText(mode: .dual) == "84/67%")
        #expect(acc.trayQuotaText(mode: .iconOnly) == nil)

        // When weekly cap is 0%, 5h mode must not mislead with 100%
        let depletedWeekly = ManagedAccount(
            email: "empty@example.com",
            token: tok,
            quota: AccountQuota(quotaGroups: [
                QuotaGroup(displayName: "Gemini Models", buckets: [
                    QuotaBucket(bucketId: "gemini-weekly", window: "weekly", remainingFraction: 0.0, resetTime: ""),
                    QuotaBucket(bucketId: "gemini-5h", window: "5h", remainingFraction: 1.0, resetTime: "")
                ])
            ])
        )
        #expect(depletedWeekly.trayQuotaText(mode: .window5h) == "0%")
        #expect(depletedWeekly.trayQuotaText(mode: .effective) == "0%")
        #expect(depletedWeekly.trayQuotaText(mode: .dual) == "100/0%")

        // Model-only fallback
        let modelOnly = ManagedAccount(
            email: "models@example.com",
            token: tok,
            quota: AccountQuota(models: [
                ModelQuota(name: "gemini-4-hydrogen", percentage: 73),
                ModelQuota(name: "gemini-3-flash", percentage: 50)
            ])
        )
        #expect(modelOnly.trayQuotaText(mode: .window5h) == "73%")
        #expect(modelOnly.trayQuotaText(mode: .dual) == "73%")

        // Error / verification / forbidden return nil (icon only)
        let verifyAcc = ManagedAccount(
            email: "verify@example.com",
            token: tok,
            quota: AccountQuota(validationRequired: true)
        )
        #expect(verifyAcc.trayQuotaText(mode: .window5h) == nil)

        var errAcc = acc
        errAcc.lastError = "Network timeout"
        #expect(errAcc.trayQuotaText(mode: .window5h) == nil)

        // Mode cycling covers all cases and wraps around
        #expect(TrayQuotaDisplayMode.window5h.next == .effective)
        #expect(TrayQuotaDisplayMode.effective.next == .dual)
        #expect(TrayQuotaDisplayMode.dual.next == .iconOnly)
        #expect(TrayQuotaDisplayMode.iconOnly.next == .window5h)
    }

    @Test("CLICredentialStore.buildSecurityUpdateCommand omits -A to prevent repeated macOS Keychain ACL prompts")
    func cliCredentialStoreSecurityCommandOmitsDashA() {
        let cmd = CLICredentialStore.buildSecurityUpdateCommand(encodedValue: "go-keyring-base64:dGVzdA==")
        #expect(cmd == "add-generic-password -U -s gemini -a antigravity -w go-keyring-base64:dGVzdA==\n")
        #expect(!cmd.contains(" -A"))
        #expect(!cmd.contains("-A\n"))
    }

    @Test("CLIAutoRotate PTY wrapper arg builder, ANSI/quota error classifier, SQLite monitor, and shell installer")
    func cliAutoRotateSupportEndToEnd() throws {
        // 1. Passthrough rules
        #expect(CLIWrapperArgBuilder.shouldPassthrough(args: [], isTTY: true, env: [:]) == false)
        #expect(CLIWrapperArgBuilder.shouldPassthrough(args: ["--model", "gemini-4-neon"], isTTY: true, env: [:]) == false)
        #expect(CLIWrapperArgBuilder.shouldPassthrough(args: [], isTTY: false, env: [:]) == true)
        #expect(CLIWrapperArgBuilder.shouldPassthrough(args: [], isTTY: true, env: ["OPENAG_RAW": "1"]) == true)
        #expect(CLIWrapperArgBuilder.shouldPassthrough(args: ["usage"], isTTY: true, env: [:]) == true)
        #expect(CLIWrapperArgBuilder.shouldPassthrough(args: ["conversations", "list"], isTTY: true, env: [:]) == true)
        #expect(CLIWrapperArgBuilder.shouldPassthrough(args: ["-p", "hello"], isTTY: true, env: [:]) == true)
        #expect(CLIWrapperArgBuilder.shouldPassthrough(args: ["--help"], isTTY: true, env: [:]) == true)

        // 2. Explicit conversation ID extraction & resume arg builder
        #expect(CLIWrapperArgBuilder.extractExplicitConversationId(from: ["--model", "gemini-4-neon", "-r", "conv-abc"]) == "conv-abc")
        #expect(CLIWrapperArgBuilder.extractExplicitConversationId(from: ["--conversation=conv-xyz"]) == "conv-xyz")
        #expect(CLIWrapperArgBuilder.extractExplicitConversationId(from: ["--continue"]) == nil)

        let resumed = CLIWrapperArgBuilder.buildResumeArguments(
            originalArgs: ["--model", "gemini-4-neon", "--effort", "xhigh", "-c", "-i", "initial prompt", "--add-dir", "/tmp/work"],
            conversationId: "conv-123",
            autoContinuePrompt: "Continue from where you left off."
        )
        #expect(resumed == [
            "--model", "gemini-4-neon",
            "--effort", "xhigh",
            "--add-dir", "/tmp/work",
            "--resume", "conv-123",
            "-i", "Continue from where you left off."
        ])

        // Manual tray reload omits -i auto-continue and preserves live model/effort overrides
        let reloaded = CLIWrapperArgBuilder.buildResumeArguments(
            originalArgs: ["--resume=old-id", "--model", "gemini-4-neon", "--effort", "medium", "--mode", "auto"],
            conversationId: "conv-123",
            autoContinuePrompt: nil,
            overrideModel: "claude-opus-5-5",
            overrideEffort: "high"
        )
        #expect(reloaded == ["--mode", "auto", "--model", "claude-opus-5-5", "--effort", "high", "--resume", "conv-123"])

        // Extract model/effort from both split flags and suffixed model ID
        let me1 = CLIWrapperArgBuilder.extractModelAndEffort(from: ["--model", "gemini-4-hydrogen-low"])
        #expect(me1.model == "gemini-4-hydrogen")
        #expect(me1.effort == "low")
        let me2 = CLIWrapperArgBuilder.extractModelAndEffort(from: ["--model=claude-sonnet-5-5", "--effort=medium"])
        #expect(me2.model == "claude-sonnet-5-5")
        #expect(me2.effort == "medium")

        // TUI status line parser handles both `auto · Model · effort` and right-aligned `shortcuts   Model · effort`
        let bar1 = CLIQuotaErrorClassifier.parseTUIStatusBarModelAndEffort(from: "? for shortcuts     auto · Gemini 4 Hydrogen · low\n")
        #expect(bar1?.model == "gemini-4-hydrogen")
        #expect(bar1?.effort == "low")
        let bar2 = CLIQuotaErrorClassifier.parseTUIStatusBarModelAndEffort(from: "esc to cancel     Claude Opus 5.5 · high")
        #expect(bar2?.model == "claude-opus-5-5")
        #expect(bar2?.effort == "high")
        let bar3 = CLIQuotaErrorClassifier.parseTUIStatusBarModelAndEffort(from: "auto · Orchestrator (Neon)")
        #expect(bar3?.model == "gemini-pro-orchestrator-neon")
        #expect(bar3?.effort == nil)

        // 3. Error classifier & ANSI stripping
        let real429 = "RESOURCE_EXHAUSTED (code 429): Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 4h24m37s."
        #expect(CLIQuotaErrorClassifier.classifyGenMetadataError(real429) == .quotaExhausted(resetHint: "4h24m37s"))
        let real403 = "transport error (PermissionDenied, HTTP 403): Verify your account to continue.: PERMISSION_DENIED (code 403): Verify your account to continue."
        #expect(CLIQuotaErrorClassifier.classifyGenMetadataError(real403) == .verificationRequired)
        #expect(CLIQuotaErrorClassifier.classifyGenMetadataError("context canceled by user") == nil)
        #expect(CLIQuotaErrorClassifier.classifyGenMetadataError("UNAVAILABLE (code 503): No capacity available for model gemini-3.8-flash-high") == nil)

        let ansiText = "\u{1B}[31mRESOURCE_EXHAUSTED (code 429)\u{1B}[0m: Individual quota reached. Resets in 3h10m."
        let stripped = CLIQuotaErrorClassifier.stripANSI(ansiText)
        #expect(stripped == "RESOURCE_EXHAUSTED (code 429): Individual quota reached. Resets in 3h10m.")
        #expect(CLIQuotaErrorClassifier.classifyPTYOutput(stripped) == .quotaExhausted(resetHint: "3h10m"))
        #expect(CLIQuotaErrorClassifier.classifyPTYOutput("We fixed HTTP 429 handling in the proxy.") == nil)

        // 4. SQLite CLIConversationMonitor (gen_metadata error + workspace path match)
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("openag-pty-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        func encodeVarint(_ v: UInt64) -> Data {
            var val = v; var d = Data()
            repeat {
                var b = UInt8(val & 0x7F); val >>= 7
                if val != 0 { b |= 0x80 }
                d.append(b)
            } while val != 0
            return d
        }
        func pbBytes(_ f: Int, _ bytes: Data) -> Data { encodeVarint(UInt64((f << 3) | 2)) + encodeVarint(UInt64(bytes.count)) + bytes }
        func pbString(_ f: Int, _ s: String) -> Data { pbBytes(f, Data(s.utf8)) }

        let dbURL = tmp.appendingPathComponent("conv-live-1.db")
        var db: OpaquePointer?
        #expect(sqlite3_open(dbURL.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        #expect(sqlite3_exec(db, """
        CREATE TABLE trajectory_metadata_blob (id INTEGER PRIMARY KEY, data BLOB);
        CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB);
        """, nil, nil, nil) == SQLITE_OK)

        func insertBlob(_ sql: String, idx: Int, blob: Data) {
            var stmt: OpaquePointer?
            #expect(sqlite3_prepare_v2(db, sql, -1, &stmt, nil) == SQLITE_OK)
            defer { sqlite3_finalize(stmt) }
            sqlite3_bind_int64(stmt, 1, Int64(idx))
            _ = blob.withUnsafeBytes { raw in
                sqlite3_bind_blob(stmt, 2, raw.baseAddress, Int32(blob.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            #expect(sqlite3_step(stmt) == SQLITE_DONE)
        }

        let wsBlob = Data("file:///Users/demo/my-project".utf8)
        insertBlob("INSERT INTO trajectory_metadata_blob(id, data) VALUES (?, ?)", idx: 1, blob: wsBlob)
        // Simulate real agy 429 error row where f1.19 is empty and only f1.21 carries the model + effort label!
        let f1 = pbString(21, "Gemini 4 Neon (XHigh)")
        let genBlob = pbBytes(1, f1) + pbString(5, real429)
        insertBlob("INSERT INTO gen_metadata(idx, data) VALUES (?, ?)", idx: 7, blob: genBlob)

        #expect(CLIConversationMonitor.dbMatchesWorkspace(dbURL, cwd: "/Users/demo/my-project") == true)
        #expect(CLIConversationMonitor.dbMatchesWorkspace(dbURL, cwd: "/Users/demo/other") == false)
        let latest = CLIConversationMonitor.latestGenRow(in: dbURL)
        #expect(latest?.rowIdx == 7)
        #expect(latest?.model == "gemini-4-neon")
        #expect(latest?.effort == "xhigh")
        #expect(latest?.error == real429)

        let detected = CLIConversationMonitor.detectActiveConversationId(
            in: tmp,
            baselineMtimes: [:],
            sessionStart: Date().timeIntervalSince1970 - 5,
            cwd: "/Users/demo/my-project"
        )
        #expect(detected == "conv-live-1")

        // 5. Shell wrapper installer (install -> idempotent reinstall -> uninstall)
        let rcURL = tmp.appendingPathComponent(".zshrc")
        let binDir = tmp.appendingPathComponent("bin")
        try "export FOO=bar\n".write(to: rcURL, atomically: true, encoding: .utf8)
        #expect(CLIShellWrapperInstaller.isShellIntegrationInstalled(rcFile: rcURL) == false)

        try CLIShellWrapperInstaller.install(helperPath: "/Applications/Open AGManager.app/Contents/Helpers/agy-pty", rcFile: rcURL, localBinDir: binDir)
        #expect(CLIShellWrapperInstaller.isShellIntegrationInstalled(rcFile: rcURL) == true)
        let afterFirst = try String(contentsOf: rcURL, encoding: .utf8)
        #expect(afterFirst.contains("export FOO=bar"))
        #expect(afterFirst.contains("agy() {"))

        // Idempotent reinstall should not duplicate marker block
        try CLIShellWrapperInstaller.install(helperPath: "/Applications/Open AGManager.app/Contents/Helpers/agy-pty", rcFile: rcURL, localBinDir: binDir)
        let afterSecond = try String(contentsOf: rcURL, encoding: .utf8)
        #expect(afterSecond == afterFirst)

        try CLIShellWrapperInstaller.uninstall(rcFile: rcURL, localBinDir: binDir)
        #expect(CLIShellWrapperInstaller.isShellIntegrationInstalled(rcFile: rcURL) == false)
        let afterUninstall = try String(contentsOf: rcURL, encoding: .utf8)
        #expect(afterUninstall.trimmingCharacters(in: .whitespacesAndNewlines) == "export FOO=bar")
    }

    @Test("Codex, Antigravity, and OpenAI translators lift in-band system/developer messages out of Anthropic messages[]")
    func codexAndTranslatorsLiftInBandSystemMessages() {
        // Exact shape sent by Claude Code when SessionStart hooks (e.g. superpowers) inject context
        let body: [String: Any] = [
            "model": "gpt-6.2-astra",
            "max_tokens": 1024,
            "system": [
                ["type": "text", "text": "Base system prompt."]
            ],
            "messages": [
                ["role": "user", "content": [["type": "text", "text": "hi"]]],
                ["role": "system", "content": [["type": "text", "text": "SessionStart hook context."]]],
                ["role": "developer", "content": "Developer guidance."],
                ["role": "assistant", "content": [["type": "text", "text": "Hello!"]]],
                ["role": "user", "content": "Next question"]
            ],
            "tools": [
                ["name": "ping", "description": "Ping tool", "input_schema": [String: Any]()]
            ]
        ]

        // 1. Codex Responses API rejects `role: "system"` in `input`, but accepts `role: "developer"` in-place
        //    AND caches `input` (whereas `instructions` is NOT prompt-cached).
        let codex = CodexTranslators.anthropicToCodexResponses(body, resolvedModel: "gpt-6.2-astra")
        let instructions = (codex["instructions"] as? String) ?? ""
        #expect(instructions == CodexTranslators.defaultInstructions)

        let inputItems = (codex["input"] as? [[String: Any]]) ?? []
        let inputRoles = inputItems.compactMap { $0["role"] as? String }
        #expect(inputRoles == ["developer", "user", "developer", "developer", "assistant", "user"])
        #expect(!inputRoles.contains("system"))
        let devTexts = inputItems
            .filter { ($0["role"] as? String) == "developer" }
            .flatMap { ($0["content"] as? [[String: Any]]) ?? [] }
            .compactMap { $0["text"] as? String }
            .joined(separator: "\n")
        #expect(devTexts.contains("Base system prompt."))
        #expect(devTexts.contains("SessionStart hook context."))
        #expect(devTexts.contains("Developer guidance."))

        // Empty tool schema gets type: "object"
        let codexTools = (codex["tools"] as? [[String: Any]]) ?? []
        let toolParams = codexTools.first?["parameters"] as? [String: Any]
        #expect((toolParams?["type"] as? String) == "object")

        // 2. Antigravity v1internal keeps leading system in systemInstruction and preserves mid-turn
        //    system/developer messages in-place as `user` in `contents` so Gemini implicit prefix cache isn't busted.
        let ag = ProxyTranslators.anthropicToAntigravity(body: body, resolvedModel: "gemini-4-neon-high", projectId: "p1")
        let req = (ag["request"] as? [String: Any]) ?? [:]
        let sysParts = ((req["systemInstruction"] as? [String: Any])?["parts"] as? [[String: Any]]) ?? []
        let sysJoined = sysParts.compactMap { $0["text"] as? String }.joined(separator: "\n")
        #expect(sysJoined.contains("Base system prompt."))
        #expect(!sysJoined.contains("SessionStart hook context."))
        let agContents = (req["contents"] as? [[String: Any]]) ?? []
        #expect(agContents.compactMap { $0["role"] as? String } == ["user", "model", "user"])
        let firstUserJoined = ((agContents.first?["parts"] as? [[String: Any]]) ?? [])
            .compactMap { $0["text"] as? String }.joined(separator: "\n")
        #expect(firstUserJoined.contains("SessionStart hook context."))
        #expect(firstUserJoined.contains("Developer guidance."))

        // Gemini tool_use parts always carry either cached thoughtSignature or official skip sentinel
        ProxyTranslators.storeThoughtSignature("sig_real_abc", for: "tu_cached")
        let agToolsBody: [String: Any] = [
            "messages": [
                ["role": "user", "content": "read"],
                ["role": "assistant", "content": [
                    ["type": "tool_use", "id": "tu_cached", "name": "read_file", "input": ["path": "/a"]],
                    ["type": "tool_use", "id": "tu_uncached", "name": "read_file", "input": ["path": "/b"]]
                ]],
                ["role": "user", "content": [
                    ["type": "tool_result", "tool_use_id": "tu_cached", "content": "ok1"],
                    ["type": "tool_result", "tool_use_id": "tu_uncached", "content": "ok2"]
                ]]
            ]
        ]
        let agToolReq = (ProxyTranslators.anthropicToAntigravity(body: agToolsBody, resolvedModel: "gemini-4-hydrogen-low", projectId: "p1")["request"] as? [String: Any]) ?? [:]
        let agToolContents = (agToolReq["contents"] as? [[String: Any]]) ?? []
        let modelParts = (agToolContents.first(where: { ($0["role"] as? String) == "model" })?["parts"] as? [[String: Any]]) ?? []
        #expect(modelParts.count == 2)
        #expect((modelParts[0]["thoughtSignature"] as? String) == "sig_real_abc")
        #expect((modelParts[1]["thoughtSignature"] as? String) == ProxyTranslators.geminiSkipThoughtSignatureSentinel)

        // 3. OpenAI cross-translator keeps top-level system at front and mid-turn system/developer in-place as user (cache-preserving)
        let oai = ProxyTranslators.anthropicRequestToOpenAI(body, model: "deepseek-v4-pro", stream: true)
        let oaiMsgs = (oai["messages"] as? [[String: Any]]) ?? []
        let oaiRoles = oaiMsgs.compactMap { $0["role"] as? String }
        #expect(oaiRoles == ["system", "user", "assistant", "user"])
        let firstSys = (oaiMsgs.first?["content"] as? String) ?? ""
        #expect(firstSys.contains("Base system prompt."))
        #expect(!firstSys.contains("SessionStart hook context."))
        let firstUser = (oaiMsgs[1]["content"] as? String) ?? ""
        #expect(firstUser.contains("SessionStart hook context."))
        #expect(firstUser.contains("Developer guidance."))
    }

    @Test("Orchestrator meta-models and GPT 3P quota eligibility work across Pro and Trial accounts")
    func orchestratorAndGptQuotaEligibility() {
        let tok = OAuthTokenData(accessToken: "a", refreshToken: "r", expiresIn: 3600, expiryTimestamp: 9_999_999_999)
        let proAcc = ManagedAccount(
            id: "pro",
            email: "pro@example.com",
            token: tok,
            quota: AccountQuota(
                models: [
                    ModelQuota(name: "gemini-4-neon", percentage: 90),
                    ModelQuota(name: "gemini-4-carbon", percentage: 90),
                    ModelQuota(name: "gemini-4-hydrogen", percentage: 90),
                    ModelQuota(name: "claude-opus-5-5", percentage: 40)
                ],
                quotaGroups: [
                    QuotaGroup(displayName: "Gemini Models", buckets: [QuotaBucket(bucketId: "g5", window: "5h", remainingFraction: 0.90, resetTime: "")]),
                    QuotaGroup(displayName: "Claude and GPT models", buckets: [QuotaBucket(bucketId: "c5", window: "5h", remainingFraction: 0.40, resetTime: "")])
                ],
                subscriptionTier: "g1-pro-tier",
                isTrial: false
            )
        )
        let trialAcc = ManagedAccount(
            id: "trial",
            email: "trial@example.com",
            token: tok,
            quota: AccountQuota(
                models: [
                    ModelQuota(name: "gemini-4-hydrogen", percentage: 100),
                    ModelQuota(name: "gemini-3-flash", percentage: 100)
                ],
                quotaGroups: [
                    QuotaGroup(displayName: "Gemini Models", buckets: [QuotaBucket(bucketId: "g5", window: "5h", remainingFraction: 1.0, resetTime: "")])
                ],
                subscriptionTier: "g1-pro-tier",
                isTrial: true
            )
        )

        #expect(proAcc.supportsModel("gemini-pro-orchestrator-neon") == true)
        #expect(proAcc.supportsModel("gemini-pro-orchestrator") == true)
        #expect(proAcc.supportsModel("gemini-pro-orchestrator-argon") == true)
        #expect(trialAcc.supportsModel("gemini-pro-orchestrator-neon") == false)
        #expect(trialAcc.supportsModel("gemini-pro-orchestrator") == false)
        #expect(trialAcc.supportsModel("gemini-pro-orchestrator-argon") == false)

        // GPT models share the Claude and GPT models (3P) quota group
        #expect(proAcc.effectiveQuotaPercentage(forModelHint: "gpt-oss-120b") == 40)
        #expect(trialAcc.effectiveQuotaPercentage(forModelHint: "gpt-oss-120b") == 0)

        // Ranking for orchestrator selects Pro, never Trial
        #expect(AccountRotation.rankedHealthyAccounts([trialAcc, proAcc], modelHint: "gemini-pro-orchestrator-neon").map(\.id) == ["pro"])
    }

    @Test("AccountRotation burns normal PRO/ULTRA accounts down to 0% before touching PRO Trial or FREE")
    func accountRotationStrictPaidBeforeTrialAndFree() {
        func makeAcc(id: String, tier: String, isTrial: Bool, pct: Double) -> ManagedAccount {
            ManagedAccount(
                id: id,
                email: "\(id)@example.com",
                token: OAuthTokenData(accessToken: "at-\(id)", refreshToken: "rt-\(id)", expiresIn: 3600, expiryTimestamp: 9_999_999_999),
                quota: AccountQuota(
                    quotaGroups: [
                        QuotaGroup(displayName: "Gemini Models", buckets: [
                            QuotaBucket(bucketId: "g5", window: "5h", remainingFraction: pct, resetTime: "")
                        ])
                    ],
                    subscriptionTier: tier,
                    isTrial: isTrial
                )
            )
        }

        let ultra1 = makeAcc(id: "ultra-1pct", tier: "g1-ultra-tier", isTrial: false, pct: 0.01)
        let pro60 = makeAcc(id: "pro-60pct", tier: "g1-pro-tier", isTrial: false, pct: 0.60)
        let pro1 = makeAcc(id: "pro-1pct", tier: "g1-pro-tier", isTrial: false, pct: 0.01)
        let pro0 = makeAcc(id: "pro-0pct", tier: "g1-pro-tier", isTrial: false, pct: 0.0)
        let trial100 = makeAcc(id: "trial-100pct", tier: "g1-pro-tier", isTrial: true, pct: 1.0)
        let trial1 = makeAcc(id: "trial-1pct", tier: "g1-pro-tier", isTrial: true, pct: 0.01)
        let free100 = makeAcc(id: "free-100pct", tier: "FREE", isTrial: false, pct: 1.0)

        let ranked = AccountRotation.rankedHealthyAccounts([pro0, free100, trial1, trial100, pro1, ultra1, pro60])
        #expect(ranked.map(\.id) == ["pro-60pct", "ultra-1pct", "pro-1pct", "trial-100pct", "trial-1pct", "free-100pct", "pro-0pct"])

        // Auto-rotate replacement strictly picks 1% normal PRO over 100% PRO Trial
        let replPaidFirst = AccountRotation.pickBestReplacement(from: AccountRotation.rankedHealthyAccounts([pro0, free100, trial100, pro1]))
        #expect(replPaidFirst?.id == "pro-1pct")

        // Only when ALL normal PRO are 0% does Trial get picked (and Trial 1% beats Free 100%)
        let replTrial = AccountRotation.pickBestReplacement(from: AccountRotation.rankedHealthyAccounts([pro0, free100, trial1]))
        #expect(replTrial?.id == "trial-1pct")

        // Only when ALL Pro & Trial are 0% does Free get picked
        let trial0 = makeAcc(id: "trial-0pct", tier: "g1-pro-tier", isTrial: true, pct: 0.0)
        let replFree = AccountRotation.pickBestReplacement(from: AccountRotation.rankedHealthyAccounts([pro0, trial0, free100]))
        #expect(replFree?.id == "free-100pct")

        // Smart Rotate stays on live paid PRO rather than jumping off onto Trial/Free when no other paid PRO has quota
        let stayOnPro = AccountRotation.pickNextForRotation(accounts: [pro60, pro0, trial100, free100], currentRefreshToken: "rt-pro-60pct")
        #expect(stayOnPro?.id == "pro-60pct")

        // Once paid PRO hits 0%, Smart Rotate immediately falls back to Trial
        let fallbackToTrial = AccountRotation.pickNextForRotation(accounts: [pro0, trial100, free100], currentRefreshToken: "rt-pro-0pct")
        #expect(fallbackToTrial?.id == "trial-100pct")
    }

    @Test("UsageAnalytics timeBuckets compute per-model token slices with top-6 + Other bucketing and exact sum invariant")
    func timeBucketsPerModelTokenDistribution() {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(secondsFromGMT: 0)!
        let now = cal.date(from: DateComponents(year: 2026, month: 12, day: 12, hour: 15, minute: 30))!
        let day0 = Int64(cal.date(from: DateComponents(year: 2026, month: 12, day: 10, hour: 12))!.timeIntervalSince1970)
        let day1 = Int64(cal.date(from: DateComponents(year: 2026, month: 12, day: 11, hour: 12))!.timeIntervalSince1970)
        let day2 = Int64(cal.date(from: DateComponents(year: 2026, month: 12, day: 12, hour: 12))!.timeIntervalSince1970)

        let events: [UsageEvent] = [
            // Same model via two different providers on day0 merges under one model slice
            UsageEvent(timestamp: day0, model: "gemini-4-neon-high", provider: "agy CLI", statusCode: 200, durationMs: 500, inputTokens: 600, outputTokens: 200),
            UsageEvent(timestamp: day0 + 60, model: "gemini-4-neon-xhigh", provider: "Antigravity", statusCode: 200, durationMs: 500, inputTokens: 300, outputTokens: 100),
            // 7 distinct models total across range -> top 6 + "Other"
            UsageEvent(timestamp: day1, model: "claude-opus-5-5-high", provider: "Antigravity", statusCode: 200, durationMs: 600, inputTokens: 800, outputTokens: 200),
            UsageEvent(timestamp: day1 + 60, model: "gpt-6.2-sol", provider: "Codex", statusCode: 200, durationMs: 400, inputTokens: 500, outputTokens: 100),
            UsageEvent(timestamp: day2, model: "claude-sonnet-5-5-high", provider: "SKD", statusCode: 200, durationMs: 400, inputTokens: 400, outputTokens: 100),
            UsageEvent(timestamp: day2 + 60, model: "deepseek-v4-pro", provider: "DeepSeek", statusCode: 200, durationMs: 400, inputTokens: 300, outputTokens: 100),
            UsageEvent(timestamp: day2 + 120, model: "gemini-4-hydrogen-low", provider: "agy CLI", statusCode: 200, durationMs: 300, inputTokens: 200, outputTokens: 50),
            UsageEvent(timestamp: day2 + 180, model: "gemini-3-flash", provider: "agy CLI", statusCode: 200, durationMs: 200, inputTokens: 100, outputTokens: 20),
            UsageEvent(timestamp: day2 + 240, model: "gpt-6-luna", provider: "Codex", statusCode: 200, durationMs: 200, inputTokens: 40, outputTokens: 10)
        ]

        let snap = UsageAnalytics.compute(events: events, range: .week7d, now: now, calendar: cal)
        #expect(snap.topTimeSeriesModels.count == 7) // top 6 + "Other"
        #expect(snap.topTimeSeriesModels.first == "Gemini 4 Neon")
        #expect(snap.topTimeSeriesModels.last == "Other")

        // Every bucket's slice token & request totals must match bucket totals exactly
        for b in snap.timeBuckets {
            let sliceTokSum = b.modelSlices.reduce(0) { $0 + $1.tokens }
            let sliceReqSum = b.modelSlices.reduce(0) { $0 + $1.requests }
            #expect(sliceTokSum == b.totalTokens)
            #expect(sliceReqSum == b.requests)
        }

        // Day 0 has merged Gemini 4 Neon (800 + 400 = 1200 tokens, 2 requests)
        let d0Bucket = snap.timeBuckets.first { $0.bucketStart == cal.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(day0))) }
        #expect(d0Bucket?.modelSlices.count == 1)
        #expect(d0Bucket?.modelSlices.first?.modelName == "Gemini 4 Neon")
        #expect(d0Bucket?.modelSlices.first?.tokens == 1200)
        #expect(d0Bucket?.modelSlices.first?.requests == 2)

        // Day 2 rolls the 7th & 8th models (120 + 50 = 170) into "Other"
        let d2Bucket = snap.timeBuckets.first { $0.bucketStart == cal.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(day2))) }
        let otherSlice = d2Bucket?.modelSlices.first { $0.modelName == "Other" }
        #expect(otherSlice?.tokens == 170)
        #expect(otherSlice?.requests == 2)
        // Last bucket (today, Dec 12 at 15:30) is marked partial; earlier days are completed
        #expect(snap.timeBuckets.last?.isPartial == true)
        #expect(snap.timeBuckets.dropLast().allSatisfy { !$0.isPartial })

        // Skewed high-volume dataset folds <0.5% micro-models into "Other" so chart stays clean
        let skewed: [UsageEvent] = [
            UsageEvent(timestamp: day1, model: "gemini-4-neon-high", provider: "agy CLI", statusCode: 200, durationMs: 400, inputTokens: 400_000_000, outputTokens: 100_000_000),
            UsageEvent(timestamp: day1, model: "claude-opus-5-5-high", provider: "SKD", statusCode: 200, durationMs: 400, inputTokens: 250_000_000, outputTokens: 50_000_000),
            UsageEvent(timestamp: day1, model: "gemini-4-hydrogen-low", provider: "agy CLI", statusCode: 200, durationMs: 400, inputTokens: 15_000_000, outputTokens: 2_500_000),
            UsageEvent(timestamp: day1, model: "gemini-4-carbon-high", provider: "Antigravity", statusCode: 200, durationMs: 400, inputTokens: 200_000, outputTokens: 33_000),
            UsageEvent(timestamp: day1, model: "claude-sonnet-5", provider: "SKD", statusCode: 200, durationMs: 400, inputTokens: 100_000, outputTokens: 29_000)
        ]
        let skewSnap = UsageAnalytics.compute(events: skewed, range: .week7d, now: now, calendar: cal)
        #expect(skewSnap.topTimeSeriesModels == ["Gemini 4 Neon", "Claude Opus 5.5", "Gemini 4 Hydrogen", "Other"])
        #expect(UsageAnalytics.humanModelName(for: "claude-sonnet-5") == "Claude Sonnet 5")
    }

    @Test("CLIAutoRotate hardening: flag values, -c/-i preservation, UTF-8 chunk boundaries, CLILogMonitor, and single-DB workspace rejection")
    func cliAutoRotateHardeningEdgeCases() throws {
        // 1. Valued-flag passthrough edge cases
        #expect(CLIWrapperArgBuilder.shouldPassthrough(args: ["-i", "-p"], isTTY: true, env: [:]) == false)
        #expect(CLIWrapperArgBuilder.shouldPassthrough(args: ["--agent", "-h"], isTTY: true, env: [:]) == false)
        #expect(CLIWrapperArgBuilder.shouldPassthrough(args: ["--add-dir", "usage"], isTTY: true, env: [:]) == false)
        #expect(CLIWrapperArgBuilder.shouldPassthrough(args: ["--model", "gemini-4-neon", "usage"], isTTY: true, env: [:]) == true)
        #expect(CLIWrapperArgBuilder.shouldPassthrough(args: ["--print-timeout=30"], isTTY: true, env: [:]) == true)
        #expect(CLIWrapperArgBuilder.shouldPassthrough(args: ["--", "-p"], isTTY: true, env: [:]) == false)

        // 2. Preserve `-c` & `-i` when conversationId is nil; strip them + `--new-project` once conversationId is known
        let earlyReload = CLIWrapperArgBuilder.buildResumeArguments(
            originalArgs: ["-c", "-i", "keep me", "--mode", "plan"],
            conversationId: nil,
            autoContinuePrompt: nil,
            overrideModel: "gemini-4-neon",
            overrideEffort: "medium",
            overrideMode: "auto",
            injectLogFilePath: "/tmp/private.log"
        )
        #expect(earlyReload == ["-c", "-i", "keep me", "--model", "gemini-4-neon", "--effort", "medium", "--mode", "auto", "--log-file", "/tmp/private.log"])

        // Respect user's explicit --log-file and strip --new-project when resuming
        let withUserLog = CLIWrapperArgBuilder.buildResumeArguments(
            originalArgs: ["--new-project", "-c", "--log-file", "/tmp/user.log", "--mode", "plan"],
            conversationId: "conv-77",
            autoContinuePrompt: nil,
            overrideMode: "accept-edits",
            injectLogFilePath: "/tmp/should-not-inject.log"
        )
        #expect(withUserLog == ["--log-file", "/tmp/user.log", "--mode", "accept-edits", "--resume", "conv-77"])
        #expect(CLIWrapperArgBuilder.extractLogFilePath(from: ["--log-file=/tmp/custom.log"]) == "/tmp/custom.log")
        #expect(CLIWrapperArgBuilder.extractMode(from: ["--mode", "plan"]) == "plan")

        // 3. UTF-8 multi-byte chunk boundary accumulator
        var acc = UTF8ChunkAccumulator()
        let sample = "Привет · ─── 🚀 Gemini 4 Neon"
        let rawBytes = Array(sample.utf8)
        var rebuilt = ""
        // Feed 1 byte at a time to split every single multi-byte sequence!
        for i in 0..<rawBytes.count {
            rebuilt.append(acc.decode(rawBytes[i...i]))
        }
        rebuilt.append(acc.flush())
        #expect(rebuilt == sample)

        // 4. CLILogMonitor & CLILogFileTailer
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("openag-log-test-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        let logURL = tmp.appendingPathComponent("agy.log")
        try "".write(to: logURL, atomically: true, encoding: .utf8)
        let tailer = CLILogFileTailer(url: logURL)
        #expect(tailer.poll() == nil)

        let batch1 = """
        I1210 14:00:01.000 server_oauth.go:226] OAuth: authenticated successfully as tester@example.com
        I1210 14:00:01.050 conversation_manager.go:1283] Streaming conversation 11111111-2222-3333-4444-555555555555
        I1210 14:00:01.100 model_config_manager.go:375] Propagating selected model override to backend: label="Gemini 4 Neon (Medium)"
        I1210 14:00:01.120 manager.go:1801] SetCycleMode called: plan
        """ + "\n"
        try batch1.write(to: logURL, atomically: false, encoding: .utf8)

        let sig1 = tailer.poll()
        #expect(sig1?.authenticatedEmail == "tester@example.com")
        #expect(sig1?.conversationId == "11111111-2222-3333-4444-555555555555")
        #expect(sig1?.model == "gemini-4-neon")
        #expect(sig1?.effort == "medium")
        #expect(sig1?.cycleMode == "plan")
        #expect(tailer.poll() == nil)

        // Incremental write with partial line split across polls
        let fh = try FileHandle(forWritingTo: logURL)
        try fh.seekToEnd()
        fh.write(Data("I1210 14:00:05.000 model_config_manager.go:375] Propagating selected model override to backend: label=\"Orchestrator".utf8))
        #expect(tailer.poll() == nil)
        fh.write(Data(" (Neon)\"\nI1210 14:00:05.050 manager.go:1801] SetCycleMode called: auto\n".utf8))
        try fh.close()

        let sig2 = tailer.poll()
        #expect(sig2?.model == "gemini-pro-orchestrator-neon")
        #expect(sig2?.effort == nil)
        #expect(sig2?.cycleMode == "auto")

        // 5. Single changed DB belonging to another workspace must NOT be hijacked
        let otherDB = tmp.appendingPathComponent("other-term.db")
        var db: OpaquePointer?
        #expect(sqlite3_open(otherDB.path, &db) == SQLITE_OK)
        defer { sqlite3_close(db) }
        #expect(sqlite3_exec(db, "CREATE TABLE trajectory_metadata_blob (id INTEGER PRIMARY KEY, data BLOB);", nil, nil, nil) == SQLITE_OK)
        var stmt: OpaquePointer?
        #expect(sqlite3_prepare_v2(db, "INSERT INTO trajectory_metadata_blob(id, data) VALUES (1, ?)", -1, &stmt, nil) == SQLITE_OK)
        let foreignPath = Data("file:///Users/demo/project-B".utf8)
        _ = foreignPath.withUnsafeBytes { raw in
            sqlite3_bind_blob(stmt, 1, raw.baseAddress, Int32(foreignPath.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        }
        #expect(sqlite3_step(stmt) == SQLITE_DONE)
        sqlite3_finalize(stmt)

        #expect(CLIConversationMonitor.dbWorkspaceMatch(otherDB, cwd: "/Users/demo/project-A") == .mismatches)
        #expect(CLIConversationMonitor.detectActiveConversationId(
            in: tmp,
            baselineMtimes: [:],
            sessionStart: Date().timeIntervalSince1970 - 5,
            cwd: "/Users/demo/project-A"
        ) == nil)
        #expect(CLIConversationMonitor.detectActiveConversationId(
            in: tmp,
            baselineMtimes: [:],
            sessionStart: Date().timeIntervalSince1970 - 5,
            cwd: "/Users/demo/project-B"
        ) == "other-term")
    }

    // MARK: - Socket Test Helpers

    private func connectLoopback(port: UInt16) -> Int32 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { return -1 }
        var tv = timeval(tv_sec: 3, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = port.bigEndian
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let res = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if res != 0 {
            Darwin.close(fd)
            return -1
        }
        return fd
    }

    private func sendRawTCP(port: UInt16, payload: Data, halfCloseWrite: Bool) -> Data {
        let fd = connectLoopback(port: port)
        guard fd >= 0 else { return Data() }
        defer { Darwin.close(fd) }
        guard Self.sendAll(payload, to: fd) else { Issue.record("Could not send request"); return Data() }
        if halfCloseWrite {
            Darwin.shutdown(fd, SHUT_WR)
        }
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n < 0 && errno == EINTR { continue }
            if n <= 0 { break }
            out.append(buf, count: n)
        }
        return out
    }

    @Test("GPT-6.3-Astra and dynamic Codex catalog discovery, routing, effort levels, stats naming, and /v1/models")
    func codex63AstraAndDynamicDiscovery() async throws {
        // 1. Parse ChatGPT backend / models_cache.json payload with priority ordering & visibility filtering
        let payloadJSON = """
        {
          "models": [
            {"slug": "gpt-6.2-sol", "display_name": "GPT-6.2-Sol", "visibility": "list", "priority": 2, "supported_in_api": true},
            {"slug": "codex-hidden-eval", "display_name": "Codex Hidden", "visibility": "hide", "priority": 0, "supported_in_api": true},
            {"slug": "gpt-6.3-astra", "display_name": "GPT-6.3-Astra", "visibility": "list", "priority": 1, "supported_in_api": true},
            {"slug": "gpt-reserve", "display_name": "GPT-Reserve", "visibility": "list", "priority": 4, "supported_in_api": false},
            {"slug": "gpt-6.4-nova", "display_name": "gpt-6.4-nova", "visibility": "list", "priority": 3, "supported_in_api": true}
          ]
        }
        """
        let parsed = CodexAuthStore.parseCodexModelsJSON(Data(payloadJSON.utf8))
        #expect(parsed.map(\.id) == ["gpt-6.3-astra", "gpt-6.2-sol", "gpt-6.4-nova"])
        #expect(parsed.map(\.name) == ["GPT 6.3 Astra", "GPT 6.2 Sol", "GPT 6.4 Nova"])

        // 2. loadCachedModels picks newer between codex_models.json and ~/.codex/models_cache.json
        let tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("openag-codex-models-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }

        let dotCodex = tmpDir.appendingPathComponent(".codex")
        try FileManager.default.createDirectory(at: dotCodex, withIntermediateDirectories: true)
        let ownModelsURL = tmpDir.appendingPathComponent("codex_models.json")
        let cliCacheURL = dotCodex.appendingPathComponent("models_cache.json")

        let olderJSON = #"{"models":[{"slug":"gpt-6.2-sol","display_name":"GPT-6.2-Sol","visibility":"list","priority":2,"supported_in_api":true}]}"#
        try Data(olderJSON.utf8).write(to: ownModelsURL)
        try FileManager.default.setAttributes([.modificationDate: Date(timeIntervalSinceNow: -600)], ofItemAtPath: ownModelsURL.path)
        try Data(payloadJSON.utf8).write(to: cliCacheURL)

        let store = CodexAuthStore(
            fileURL: tmpDir.appendingPathComponent("codex_auth.json"),
            modelsFileURL: ownModelsURL,
            homeDirectory: tmpDir
        )
        let cached = store.loadCachedModels()
        #expect(cached.map(\.id) == ["gpt-6.3-astra", "gpt-6.2-sol", "gpt-6.4-nova"])

        // 3. Built-in & merged Codex catalog includes gpt-6.3-astra first and preserves extras
        var cfg = ProxyConfig()
        let baseCatalog = cfg.catalogModels(accounts: [])
        let baseCodex = baseCatalog.filter { $0.providerLabel == "Codex" }
        #expect(baseCodex.first?.id == "gpt-6.3-astra")
        #expect(baseCodex.first?.name == "GPT 6.3 Astra")

        let merged = ProxyConfig.mergedCodexModels(discovered: cached)
        #expect(merged.map(\.id) == ["gpt-6.3-astra", "gpt-6.2-sol", "gpt-6.4-nova"])
        #expect(!merged.contains(where: { $0.id == "gpt-5.4" }))
        #expect(ProxyConfig.mergedCodexModels(discovered: []).first?.id == "gpt-6.3-astra")

        // 4. Routing & model resolution recognize gpt-6.3-astra, codex/ prefix, [1m], gpt-7.*, and dynamic models
        let dynamicCodex = [CatalogModel(id: "future-codex-model", name: "Future Codex", providerLabel: "Codex")]
        #expect(cfg.resolveRoute(for: "gpt-6.3-astra").targetId == ProxyConfig.codexTargetId)
        #expect(cfg.resolveRoute(for: "gpt-7-mini").targetId == ProxyConfig.codexTargetId)
        #expect(cfg.resolveRoute(for: "codex/gpt-6.3-astra[1m]").targetId == ProxyConfig.codexTargetId)
        #expect(cfg.resolveRoute(for: "future-codex-model[1m]", codexModels: dynamicCodex).targetId == ProxyConfig.codexTargetId)
        #expect(CodexTranslators.resolveCodexModel("codex/gpt-6.3-astra[1m]") == "gpt-6.3-astra")
        #expect(CodexTranslators.resolveCodexModel("future-codex-model[1m]", knownCodexModels: dynamicCodex) == "future-codex-model")
        #expect(CodexTranslators.resolveReasoningEffort("max", model: "gpt-7-mini") == "max")

        // 5. Reasoning efforts on gpt-6.3-astra (including ultra & persistent) and Antigravity clamping
        #expect(CodexTranslators.resolveReasoningEffort("low", model: "gpt-6.3-astra") == "low")
        #expect(CodexTranslators.resolveReasoningEffort("xhigh", model: "gpt-6.3-astra") == "xhigh")
        #expect(CodexTranslators.resolveReasoningEffort("max", model: "gpt-6.3-astra") == "max")
        #expect(CodexTranslators.resolveReasoningEffort("ultra", model: "gpt-6.3-astra") == "max")
        #expect(CodexTranslators.resolveReasoningEffort("persistent", model: "gpt-6.3-astra") == "max")
        #expect(CodexTranslators.resolveReasoningEffort("persistent", model: "gpt-6.2-sol") == "max")
        #expect(CodexTranslators.resolveReasoningEffort("ultra", model: "gpt-5.4") == "xhigh")
        #expect(ProxyTranslators.normalizeEffortLevel("ultra") == "ultra")
        #expect(ProxyTranslators.normalizeEffortLevel("persistent") == "persistent")
        #expect(ProxyTranslators.resolveAntigravityModel("gemini-4-neon", effort: "persistent") == "gemini-4-neon-xhigh")
        #expect(ProxyTranslators.resolveAntigravityModel("claude-sonnet-5-5", effort: "ultra") == "claude-sonnet-5-5-high")

        // 6. Stats naming & effort parsing for GPT-6.3-Astra and ultra/persistent
        #expect(UsageAnalytics.humanModelName(for: "gpt-6.3-astra") == "GPT 6.3 Astra")
        #expect(UsageAnalytics.humanModelName(for: "gpt-6.4-nova") == "GPT 6.4 Nova")
        let parsedPersistent = UsageEvent.parseModelAndEffort("gpt-6.3-astra (persistent)")
        #expect(parsedPersistent.baseModel == "gpt-6.3-astra")
        #expect(parsedPersistent.effort == "persistent")
        let parsedUltra = UsageEvent.parseModelAndEffort("gpt-6.3-astra (ultra)")
        #expect(parsedUltra.baseModel == "gpt-6.3-astra")
        #expect(parsedUltra.effort == "ultra")

        // 7. LocalProxyServer /v1/models reflects built-in gpt-6.3-astra and dynamic updateCodexModels
        struct ModelsListPayload: Decodable {
            struct Row: Decodable { let id: String }
            let data: [Row]
        }
        struct SingleModelPayload: Decodable { let id: String }

        cfg.codexEnabled = true
        let srv = LocalProxyServer(config: cfg, accounts: [], codexStore: store)
        try srv.start(port: 0)
        defer { srv.stop() }
        let port = srv.activePort

        let listReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/models")!)
        let (listData1, listResp1) = try await URLSession.shared.data(for: listReq)
        #expect((listResp1 as? HTTPURLResponse)?.statusCode == 200)
        let decoded1 = try JSONDecoder().decode(ModelsListPayload.self, from: listData1)
        #expect(decoded1.data.map(\.id).contains("gpt-6.3-astra"))

        srv.updateCodexModels([CatalogModel(id: "gpt-6.4-nova", name: "GPT 6.4 Nova", providerLabel: "Codex")])
        let (listData2, _) = try await URLSession.shared.data(for: listReq)
        let decoded2 = try JSONDecoder().decode(ModelsListPayload.self, from: listData2)
        #expect(!decoded2.data.map(\.id).contains("gpt-6.3-astra"))
        #expect(decoded2.data.map(\.id).contains("gpt-6.4-nova"))

        srv.updateCodexModels([
            CatalogModel(id: "gpt-6.3-astra", name: "GPT 6.3 Astra", providerLabel: "Codex"),
            CatalogModel(id: "gpt-6.4-nova", name: "GPT 6.4 Nova", providerLabel: "Codex")
        ])
        let singleReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/models/gpt-6.3-astra")!)
        let (singleData, singleResp) = try await URLSession.shared.data(for: singleReq)
        #expect((singleResp as? HTTPURLResponse)?.statusCode == 200)
        let singleDecoded = try JSONDecoder().decode(SingleModelPayload.self, from: singleData)
        #expect(singleDecoded.id == "gpt-6.3-astra")

        // 8. Background client resync preserves user's selected Claude Code /model if still valid
        let fakeHome = FileManager.default.temporaryDirectory.appendingPathComponent("openag-preserve-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: fakeHome, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: fakeHome) }
        let catalogA = cfg.catalogModels(accounts: [], codexModels: cached)
        try ClientConfigHelper.applyToClaudeCode(baseURL: "http://127.0.0.1:8317", apiKey: "sk-local", model: "gpt-6.3-astra", models: catalogA, homeDirectory: fakeHome)
        try ClientConfigHelper.applyToClaudeCode(baseURL: "http://127.0.0.1:8317", apiKey: "sk-local", model: "ag/claude-sonnet-5-5", models: catalogA, preserveExistingModel: true, homeDirectory: fakeHome)
        let settingsData = try Data(contentsOf: fakeHome.appendingPathComponent(".claude/settings.json"))
        let settingsRoot = try JSONSerialization.jsonObject(with: settingsData) as? [String: Any]
        #expect((settingsRoot?["model"] as? String) == "gpt-6.3-astra")
        let settingsEnv = settingsRoot?["env"] as? [String: Any]
        #expect((settingsEnv?["ANTHROPIC_MODEL"] as? String) == "gpt-6.3-astra")
    }

    @Test("Codex tool translation sets strict: false to prevent forced optional enum parameters and preserves tool errors")
    func codexToolStrictFalseAndToolErrorPrefix() {
        let calls: [[String: Any]] = (1...4).map { index in
            ["type": "tool_use", "id": "call_\(index)", "name": "Agent", "input": ["description": "test", "prompt": "run"]]
        }
        let anthBody: [String: Any] = [
            "model": "gpt-6.3-astra",
            "messages": [
                ["role": "assistant", "content": calls],
                ["role": "user", "content": [
                    ["type": "tool_result", "tool_use_id": "call_1", "is_error": true, "content": "Cannot create agent worktree"],
                    ["type": "tool_result", "tool_use_id": "call_2", "is_error": true, "content": "Error: already prefixed"],
                    ["type": "tool_result", "tool_use_id": "call_3", "is_error": true, "content": ""],
                    ["type": "tool_result", "tool_use_id": "call_4", "is_error": true, "content": "<tool_use_error>Task stopped</tool_use_error>"]
                ]]
            ],
            "tools": [
                [
                    "name": "Agent",
                    "description": "Launch subagent",
                    "input_schema": [
                        "type": "object",
                        "properties": [
                            "description": ["type": "string"],
                            "prompt": ["type": "string"],
                            "isolation": ["type": "string", "enum": ["worktree"]]
                        ],
                        "required": ["description", "prompt"]
                    ]
                ]
            ]
        ]
        let codexReq = CodexTranslators.anthropicToCodexResponses(anthBody, resolvedModel: "gpt-6.3-astra")
        let codexTools = (codexReq["tools"] as? [[String: Any]]) ?? []
        #expect(codexTools.count == 1)
        #expect((codexTools[0]["strict"] as? Bool) == false)

        let inputs = ((codexReq["input"] as? [[String: Any]]) ?? []).filter { $0["type"] as? String == "function_call_output" }
        #expect((inputs.first(where: { ($0["call_id"] as? String) == "call_1" })?["output"] as? String) == "Error: Cannot create agent worktree")
        #expect((inputs.first(where: { ($0["call_id"] as? String) == "call_2" })?["output"] as? String) == "Error: already prefixed")
        #expect((inputs.first(where: { ($0["call_id"] as? String) == "call_3" })?["output"] as? String) == "Error: Tool execution failed")
        #expect((inputs.first(where: { ($0["call_id"] as? String) == "call_4" })?["output"] as? String) == "<tool_use_error>Task stopped</tool_use_error>")

        let oaiBody: [String: Any] = [
            "model": "gpt-6.3-astra",
            "messages": [["role": "user", "content": "hi"]],
            "tools": [
                ["type": "function", "function": ["name": "Agent", "parameters": [String: Any]()]],
                ["type": "function", "function": ["name": "StrictFn", "strict": true, "parameters": ["type": "object", "properties": [String: Any]()]]]
            ]
        ]
        let codexFromOAI = CodexTranslators.openAIToCodexResponses(oaiBody, resolvedModel: "gpt-6.3-astra")
        let oaiTools = (codexFromOAI["tools"] as? [[String: Any]]) ?? []
        #expect(oaiTools.count == 2)
        #expect((oaiTools[0]["strict"] as? Bool) == false)
        let normParams = oaiTools[0]["parameters"] as? [String: Any]
        #expect((normParams?["type"] as? String) == "object")
        #expect((oaiTools[1]["strict"] as? Bool) == true)
    }

    @Test("CLIAutoRotate prevents false swaps on resize redraws, code/prose text, terminal focus/mouse events, and rewinds")
    func cliAutoRotateFalseTriggerGuards() throws {
        // 1. stripANSI separates TUI rows on cursor positioning & lone CR while preserving SGR lines
        let tuiRedraw = "\u{1B}[12;1H⚠ Individual quota reached. Please upgrade your subscription to increase your limits. Resets in 3h8m34s.\u{1B}[13;1HError ID: 5a28dc65-cc30-4fb9-a1b4-0429d96d4d12-613"
        let stripped = CLIQuotaErrorClassifier.stripANSI(tuiRedraw)
        let detailed = CLIQuotaErrorClassifier.classifyPTYOutputDetailed(stripped)
        #expect(detailed?.trigger == .quotaExhausted(resetHint: "3h8m34s"))
        #expect(detailed?.errorId == "5a28dc65-cc30-4fb9-a1b4-0429d96d4d12-613")

        // Wrapped narrow-terminal banner across 2 lines still matches and extracts reset hint + Error ID
        let wrappedBanner = """
        ⚠ Individual quota reached. Please upgrade your
        subscription to increase your limits. Resets in 2h15m.
        Error ID: 99999999-aaaa-bbbb-cccc-1234567890ab
        """
        let wrappedMatch = CLIQuotaErrorClassifier.classifyPTYOutputDetailed(wrappedBanner)
        #expect(wrappedMatch?.trigger == .quotaExhausted(resetHint: "2h15m"))
        #expect(wrappedMatch?.errorId == "99999999-aaaa-bbbb-cccc-1234567890ab")

        // 2. Reject code lines, quoted prose, chat replies, and Open AGManager's own rotation banner
        #expect(CLIQuotaErrorClassifier.classifyPTYOutput(#"if lower.contains("individual quota reached") {"#) == nil)
        #expect(CLIQuotaErrorClassifier.classifyPTYOutput("Why did I see \"Individual quota reached. Resets in 3h0m28s.\" earlier?") == nil)
        #expect(CLIQuotaErrorClassifier.classifyPTYOutput("↻ Open AGManager · quota reached (resets in 3h0m28s) on test@example.com → switched") == nil)
        #expect(CLIQuotaErrorClassifier.classifyPTYOutput("We discussed Individual quota reached errors in the docs.") == nil)

        // Status bar parser rejects code/quoted strings and Open AGManager notices
        #expect(CLIQuotaErrorClassifier.parseTUIStatusBarModelAndEffort(from: #"let s = "auto · Gemini 4 Neon · low""#) == nil)
        #expect(CLIQuotaErrorClassifier.parseTUIStatusBarModelAndEffort(from: "↻ Open AGManager · switched · Gemini 4 Neon · low") == nil)

        // 3. CLIInputClassifier distinguishes focus/mouse/DA/OSC terminal replies from real keystrokes
        let focusIn = Array("\u{1B}[I".utf8)
        let focusOut = Array("\u{1B}[O".utf8)
        let sgrMouse = Array("\u{1B}[<35;42;12M\u{1B}[<35;43;12m".utf8)
        let daReply = Array("\u{1B}[?62;22c".utf8)
        let cprReply = Array("\u{1B}[24;1R".utf8)
        let oscColor = Array("\u{1B}]11;rgb:1e1e/1e1e/1e1e\u{07}".utf8)
        #expect(CLIInputClassifier.classify(focusIn[...]) == .init(hasRealKeystroke: false, hasEnterKey: false))
        #expect(CLIInputClassifier.classify(focusOut[...]) == .init(hasRealKeystroke: false, hasEnterKey: false))
        #expect(CLIInputClassifier.classify(sgrMouse[...]) == .init(hasRealKeystroke: false, hasEnterKey: false))
        #expect(CLIInputClassifier.classify(daReply[...]) == .init(hasRealKeystroke: false, hasEnterKey: false))
        #expect(CLIInputClassifier.classify(cprReply[...]) == .init(hasRealKeystroke: false, hasEnterKey: false))
        #expect(CLIInputClassifier.classify(oscColor[...]) == .init(hasRealKeystroke: false, hasEnterKey: false))

        let realTyping = Array("hello".utf8)
        let enterKey = Array("\r".utf8)
        let shiftTab = Array("\u{1B}[Z".utf8)
        let arrowUp = Array("\u{1B}[A".utf8)
        let standaloneEsc = Array("\u{1B}".utf8)
        #expect(CLIInputClassifier.classify(realTyping[...]) == .init(hasRealKeystroke: true, hasEnterKey: false))
        #expect(CLIInputClassifier.classify(enterKey[...]) == .init(hasRealKeystroke: true, hasEnterKey: true))
        #expect(CLIInputClassifier.classify(shiftTab[...]) == .init(hasRealKeystroke: true, hasEnterKey: false))
        #expect(CLIInputClassifier.classify(arrowUp[...]) == .init(hasRealKeystroke: true, hasEnterKey: false))
        #expect(CLIInputClassifier.classify(standaloneEsc[...]) == .init(hasRealKeystroke: true, hasEnterKey: false))

        // 4. CLILogMonitor detects turn start, cancel/rewind, RerenderAll redraws, and active=true vs active=false resume
        let redrawLog = """
        I1215 17:57:55.534 server.go:4095] GetConversationDetail: found conversation 1ff80ff1-b65a-44e1-8e8e-b670403fe08d (active=false)
        I1215 17:57:55.598 manager.go:1427] Window redraw committed (RerenderAll) for conversation 1ff80ff1-b65a-44e1-8e8e-b670403fe08d (epoch 2, items 5) after 3ms
        """
        let redrawSig = CLILogMonitor.parseLogChunk(redrawLog)
        #expect(redrawSig.didRedraw == true)
        #expect(redrawSig.didSendUserMessage == false)
        #expect(redrawSig.resumedActiveCascade == false)

        let turnLog = """
        I1215 18:01:20.484 conversation_manager.go:1594] Forwarding user message to conversation 1ff80ff1-b65a-44e1-8e8e-b670403fe08d (items=1, media=0)
        """
        let turnSig = CLILogMonitor.parseLogChunk(turnLog)
        #expect(turnSig.didSendUserMessage == true)
        #expect(turnSig.didCancelOrRewind == false)

        let rewindLog = """
        I1215 18:01:26.271 conversation_manager.go:3233] Rewinding conversation 1ff80ff1-b65a-44e1-8e8e-b670403fe08d to step 811 (conversationOnly=false)
        """
        let rewindSig = CLILogMonitor.parseLogChunk(rewindLog)
        #expect(rewindSig.didCancelOrRewind == true)
        #expect(rewindSig.didSendUserMessage == false)

        let activeResumeLog = """
        I1215 18:02:00.100 server.go:4095] GetConversationDetail: found conversation 1ff80ff1-b65a-44e1-8e8e-b670403fe08d (active=true)
        """
        #expect(CLILogMonitor.parseLogChunk(activeResumeLog).resumedActiveCascade == true)

        // 5. Subagent DB quota corroboration ignores untouched baseline DBs and catches freshly written subagent 429 DB
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("openag-subagent-db-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        func encodeVarint(_ v: UInt64) -> Data {
            var val = v; var d = Data()
            repeat {
                var b = UInt8(val & 0x7F); val >>= 7
                if val != 0 { b |= 0x80 }
                d.append(b)
            } while val != 0
            return d
        }
        func pbBytes(_ f: Int, _ bytes: Data) -> Data { encodeVarint(UInt64((f << 3) | 2)) + encodeVarint(UInt64(bytes.count)) + bytes }
        func pbString(_ f: Int, _ s: String) -> Data { pbBytes(f, Data(s.utf8)) }

        func makeQuotaDB(name: String, errorText: String) throws -> URL {
            let u = tmp.appendingPathComponent("\(name).db")
            var db: OpaquePointer?
            #expect(sqlite3_open(u.path, &db) == SQLITE_OK)
            defer { sqlite3_close(db) }
            #expect(sqlite3_exec(db, "CREATE TABLE gen_metadata (idx INTEGER PRIMARY KEY, data BLOB);", nil, nil, nil) == SQLITE_OK)
            let f1 = pbString(21, "Gemini 4 Neon (High)")
            let blob = pbBytes(1, f1) + pbString(5, errorText)
            var stmt: OpaquePointer?
            #expect(sqlite3_prepare_v2(db, "INSERT INTO gen_metadata(idx, data) VALUES (1, ?)", -1, &stmt, nil) == SQLITE_OK)
            defer { sqlite3_finalize(stmt) }
            _ = blob.withUnsafeBytes { raw in
                sqlite3_bind_blob(stmt, 1, raw.baseAddress, Int32(blob.count), unsafeBitCast(-1, to: sqlite3_destructor_type.self))
            }
            #expect(sqlite3_step(stmt) == SQLITE_DONE)
            return u
        }

        let oldErr = "RESOURCE_EXHAUSTED (code 429): Individual quota reached. Resets in 3h0m28s."
        _ = try makeQuotaDB(name: "old-session", errorText: oldErr)
        let baseline = CLIConversationMonitor.snapshotMtimes(in: tmp)
        let turnStart = Date().timeIntervalSince1970

        // Untouched baseline DB with old 429 must NOT trigger
        #expect(CLIConversationMonitor.findRecentQuotaErrorInAnyDB(in: tmp, baselineMtimes: baseline, modifiedAfter: turnStart) == nil)

        // Freshly written subagent DB after turnStart MUST trigger
        let subDB = try makeQuotaDB(name: "subagent-1", errorText: "RESOURCE_EXHAUSTED (code 429): Individual quota reached. Resets in 1h12m.")
        let subHit = CLIConversationMonitor.findRecentQuotaErrorInAnyDB(in: tmp, baselineMtimes: baseline, modifiedAfter: turnStart, excludingConversationId: "old-session")
        #expect(subHit?.conversationId == "subagent-1")
        #expect(subHit?.trigger == .quotaExhausted(resetHint: "1h12m"))
        #expect(subHit?.model == "gemini-4-neon")

        // 6. fileFingerprint must distinguish rapid same-second / same-page SQLite commits via ns mtime + change counter
        let fpBefore = CLIConversationMonitor.fileFingerprint(forDB: subDB)
        var sdb: OpaquePointer?
        #expect(sqlite3_open(subDB.path, &sdb) == SQLITE_OK)
        #expect(sqlite3_exec(sdb, "INSERT INTO gen_metadata(idx, data) VALUES (2, X'0102');", nil, nil, nil) == SQLITE_OK)
        sqlite3_close(sdb)
        let fpAfter = CLIConversationMonitor.fileFingerprint(forDB: subDB)
        #expect(fpBefore != fpAfter)
    }

    @Test("AGYPoolSupport compact table, capability tags, model alias folding, and account selection")
    func agyPoolSupportEndToEnd() {
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        let reset2h = ISO8601DateFormatter().string(from: now.addingTimeInterval(7200 + 600))

        func mkAcc(
            id: String,
            email: String,
            tier: String,
            isTrial: Bool,
            g5: Double?,
            g7: Double?,
            c5: Double?,
            c7: Double?,
            models: [String],
            gDesc: String = "Models: Gemini 4 Neon, Gemini 4 Carbon, Gemini 4 Hydrogen",
            disabled: Bool = false
        ) -> ManagedAccount {
            var groups: [QuotaGroup] = []
            if g5 != nil || g7 != nil {
                var buckets: [QuotaBucket] = []
                if let g5 {
                    buckets.append(QuotaBucket(bucketId: "g-5h", window: "5h", remainingFraction: g5, resetTime: g5 == 0 ? reset2h : "", displayName: "Five Hour"))
                }
                if let g7 {
                    buckets.append(QuotaBucket(bucketId: "g-7d", window: "weekly", remainingFraction: g7, resetTime: g7 == 0 ? reset2h : "", displayName: "Weekly"))
                }
                groups.append(QuotaGroup(displayName: "Gemini Models", description: gDesc, buckets: buckets))
            }
            if c5 != nil || c7 != nil {
                var buckets: [QuotaBucket] = []
                if let c5 {
                    buckets.append(QuotaBucket(bucketId: "c-5h", window: "5h", remainingFraction: c5, resetTime: "", displayName: "Five Hour"))
                }
                if let c7 {
                    buckets.append(QuotaBucket(bucketId: "c-7d", window: "weekly", remainingFraction: c7, resetTime: "", displayName: "Weekly"))
                }
                groups.append(QuotaGroup(displayName: "Claude and GPT models", description: "Claude Opus/Sonnet", buckets: buckets))
            }
            let modelQuotas = models.map { ModelQuota(name: $0, percentage: 100, resetTime: "") }
            let quota = AccountQuota(
                models: modelQuotas,
                quotaGroups: groups,
                subscriptionTier: tier,
                tierDisplayName: isTrial ? "Google AI Pro · Trial" : "Google AI Pro",
                isTrial: isTrial,
                isForbidden: false,
                lastUpdated: Int64(now.timeIntervalSince1970)
            )
            return ManagedAccount(
                id: id,
                email: email,
                token: OAuthTokenData(accessToken: "at", refreshToken: "rt-\(id)", expiresIn: 3600, expiryTimestamp: Int64(now.timeIntervalSince1970) + 3600),
                quota: quota,
                disabled: disabled
            )
        }

        let proActive = mkAcc(id: "p1", email: "alpha@example.com", tier: "PRO", isTrial: false, g5: 0.90, g7: 0.20, c5: 1.0, c7: 0.80, models: ["gemini-4-neon", "gemini-4-hydrogen", "claude-opus-5-5"])
        let proDepletedG = mkAcc(id: "p2", email: "beta@example.com", tier: "PRO", isTrial: false, g5: 1.0, g7: 0.0, c5: 1.0, c7: 0.70, models: ["claude-opus-5-5"])
        let trialHydro = mkAcc(id: "t1", email: "trial-one@example.com", tier: "PRO", isTrial: true, g5: 1.0, g7: 0.95, c5: nil, c7: nil, models: ["gemini-4-hydrogen"], gDesc: "Models: Gemini 4 Hydrogen")
        let offAcc = mkAcc(id: "p3", email: "paused@example.com", tier: "PRO", isTrial: false, g5: 1.0, g7: 1.0, c5: 1.0, c7: 1.0, models: ["gemini-4-neon"], disabled: true)
        let accounts = [offAcc, trialHydro, proDepletedG, proActive]

        // 1. Capability tags
        #expect(AGYPoolFormatter.capabilityTag(for: proActive) == "neon+helium+claude")
        #expect(AGYPoolFormatter.capabilityTag(for: proDepletedG) == "neon+helium+claude")
        #expect(AGYPoolFormatter.capabilityTag(for: trialHydro) == "hydro-only")

        // 2. Compact table formatting (minimal tokens, sorted non-trial Pro -> Trial, active `*`, reset countdown on 0%)
        let table = AGYPoolFormatter.formatCompactTable(accounts: accounts, activeEmail: "alpha@example.com", now: now)
        let lines = table.split(separator: "\n").map(String.init)
        #expect(lines.count == 5)
        #expect(lines[1].contains("alpha@example.com | pro | neon+helium+claude | 90/20% | 100/80% | ok*"))
        #expect(lines[2].contains("beta@example.com | pro | neon+helium+claude | 100/0(2h10m)% | 100/70% | ok"))
        #expect(lines[3].contains("paused@example.com | pro | neon+helium+claude | 100/100% | 100/100% | off"))
        #expect(lines[4].contains("trial-one@example.com | trial | hydro-only | 100/95% | - | ok"))

        // 3. Model alias normalization & argument preparation (including valued flag protection & suffixed --effort override)
        #expect(AGYPoolSelector.normalizeModelID("neon", effort: "xhigh") == "gemini-4-neon-xhigh")
        #expect(AGYPoolSelector.normalizeModelID("helium") == "gemini-helium-xhigh")
        #expect(AGYPoolSelector.normalizeModelID("helium-xhigh") == "gemini-helium-xhigh")
        #expect(AGYPoolSelector.normalizeModelID("helium-low", effort: "xhigh") == "gemini-helium-xhigh")
        #expect(AGYPoolSelector.normalizeModelID("gemini-4-helium-xhigh") == "gemini-helium-xhigh")
        #expect(AGYPoolSelector.normalizeModelID("gemini-4-neon-high", effort: "xhigh") == "gemini-4-neon-xhigh")
        #expect(AGYPoolSelector.normalizeModelID("hydro-xhigh", effort: "low") == "gemini-4-hydrogen-low")
        #expect(AGYPoolSelector.normalizeModelID("claude-opus-5-5-low", effort: "xhigh") == "claude-opus-5-5-high")
        #expect(AGYPoolSelector.normalizeModelID("hydro", effort: "low") == "gemini-4-hydrogen-low")
        #expect(AGYPoolSelector.normalizeModelID("opus") == "claude-opus-5-5-high")
        let prep = AGYPoolSelector.prepareAgyArguments(from: ["-m", "neon", "--effort", "xhigh", "--quiet", "-p", "solve it"])
        #expect(prep.modelHint == "gemini-4-neon-xhigh")
        #expect(prep.agyArgs == ["--model", "gemini-4-neon-xhigh", "-p", "solve it"])
        #expect(prep.quietMeta == true)

        // Values of valued `agy` flags like `-p "-q"` or `-p "--log-file=/tmp/fake"` must NEVER be stolen!
        let flagLikePrompt = AGYPoolSelector.prepareAgyArguments(from: ["-m", "hydro-low", "-p", "-q", "--add-dir", "-m"])
        #expect(flagLikePrompt.quietMeta == false)
        #expect(flagLikePrompt.modelHint == "gemini-4-hydrogen-low")
        #expect(flagLikePrompt.agyArgs == ["--model", "gemini-4-hydrogen-low", "-p", "-q", "--add-dir", "-m"])
        #expect(CLIWrapperArgBuilder.extractLogFilePath(from: ["-p", "--log-file=/tmp/fake", "-m", "hydro-low"]) == nil)
        #expect(CLIWrapperArgBuilder.extractLogFilePath(from: ["-p", "--log-file", "--log-file", "/tmp/real.log"]) == "/tmp/real.log")

        // 4. Account resolution, lease-aware parallel load-spreading, & pre-flight capability checks
        let trialHydro2 = mkAcc(id: "t2", email: "trial-two@example.com", tier: "PRO", isTrial: true, g5: 1.0, g7: 0.08, c5: nil, c7: nil, models: ["gemini-4-hydrogen"], gDesc: "Models: Gemini 4 Hydrogen")
        let allWith2Trials = accounts + [trialHydro2]

        #expect((try? AGYPoolSelector.selectAccount(selector: "1", from: accounts, modelHint: "gemini-4-neon-high").get().email) == "alpha@example.com")
        #expect((try? AGYPoolSelector.selectAccount(selector: "trial-one", from: accounts, modelHint: "gemini-4-hydrogen-high").get().email) == "trial-one@example.com")
        #expect((try? AGYPoolSelector.selectAccount(selector: "trial", from: allWith2Trials, modelHint: "gemini-4-hydrogen-high").get().email) == "trial-one@example.com")
        // Even with a large quota gap (95% vs 8%), an active lease on trial-one spreads the 2nd parallel call to idle trial-two!
        #expect((try? AGYPoolSelector.selectAccount(selector: "trial", from: allWith2Trials, modelHint: "gemini-4-hydrogen-high", activeLeaseCounts: ["t1": 1]).get().email) == "trial-two@example.com")
        // Busy paid Pro accounts NEVER spill onto Trial while paid quota remains
        #expect((try? AGYPoolSelector.selectAccount(selector: "auto", from: allWith2Trials, modelHint: "gemini-4-hydrogen-high", activeLeaseCounts: ["p1": 4]).get().email) == "alpha@example.com")
        #expect((try? AGYPoolSelector.selectAccount(selector: "auto", from: accounts, modelHint: "gemini-4-neon-high").get().email) == "alpha@example.com")

        // 5. AGYPoolLeaseStore registers live PIDs, prunes dead PIDs, and shows `(Nrun)` in compact table
        let leaseURL = FileManager.default.temporaryDirectory.appendingPathComponent("openag-leases-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: leaseURL) }
        AGYPoolLeaseStore.register(pid: 1001, accountId: "t1", in: leaseURL, now: 1000, isAlive: { $0 == 1001 || $0 == 1002 })
        AGYPoolLeaseStore.register(pid: 9999, accountId: "t1", in: leaseURL, now: 1000, isAlive: { $0 == 1001 || $0 == 1002 })
        let counts = AGYPoolLeaseStore.activeCounts(from: leaseURL, now: 1005, isAlive: { $0 == 1001 })
        #expect(counts == ["t1": 1])
        let busyTable = AGYPoolFormatter.formatCompactTable(accounts: accounts, activeEmail: "alpha@example.com", activeLeaseCounts: counts, now: now)
        #expect(busyTable.contains("trial-one@example.com | trial | hydro-only | 100/95% | - | ok(1run)"))
        AGYPoolLeaseStore.unregister(pid: 1001, in: leaseURL, now: 1006, isAlive: { $0 == 1001 })
        #expect(AGYPoolLeaseStore.activeCounts(from: leaseURL, now: 1006, isAlive: { _ in true }).isEmpty)

        // Requesting Neon on a hydro-only Trial account must fail fast before spawning `agy`
        if case .failure(.unsupportedModel(let email, let caps, _)) = AGYPoolSelector.selectAccount(selector: "trial-one", from: accounts, modelHint: "gemini-4-neon-high") {
            #expect(email == "trial-one@example.com")
            #expect(caps == "hydro-only")
        } else {
            Issue.record("Expected unsupportedModel failure for Neon on hydro-only Trial account")
        }
        // Disabled account rejected
        if case .failure(.accountUnhealthy(let email, _)) = AGYPoolSelector.selectAccount(selector: "paused", from: accounts) {
            #expect(email == "paused@example.com")
        } else {
            Issue.record("Expected accountUnhealthy failure for disabled account")
        }
    }

    @Test("Codex WAF responses never rotate accounts or mutate quota")
    func codexWAF() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CodexAuthStore(fileURL: dir.appendingPathComponent("auth.json"), homeDirectory: dir)
        for id in ["waf", "standby"] {
            let auth = CodexAuthData(accessToken: UUID().uuidString, refreshToken: "", expiresAt: Int64(Date().timeIntervalSince1970) + 3600, accountId: id)
            try store.upsertAccount(auth: auth, quota: CodexQuotaSnapshot(planType: "plus", primaryUsedPercent: 10))
        }
        #expect(CodexAuthStore.parseWhamUsageJSON(Data("{}".utf8)) == nil)
        let before = store.loadAccounts()
        let upstream = MockCodexFailoverUpstreamServer()
        let port = try upstream.start()
        defer { upstream.stop() }
        let proxy = LocalProxyServer(config: ProxyConfig(port: 0, defaultTargetId: ProxyConfig.codexTargetId, antigravityEnabled: false, codexEnabled: true), codexStore: store, codexResponsesURL: URL(string: "http://127.0.0.1:\(port)/codex/responses")!)
        try proxy.start(port: 0)
        defer { proxy.stop() }
        var req = URLRequest(url: URL(string: "http://127.0.0.1:\(proxy.activePort)/v1/messages")!)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req.httpBody = Data(#"{"model":"gpt-6.3-astra","messages":[{"role":"user","content":"test"}]}"#.utf8)
        let (_, resp) = try await URLSession.shared.data(for: req)
        #expect((resp as? HTTPURLResponse)?.statusCode == 403)
        #expect(upstream.seenAccountIds == ["waf"])
        #expect(store.loadAccounts() == before)
        #expect(store.activeAccountId() == "waf")
        #expect(proxy.activeCodexSessionCounts().isEmpty)
        for status in [402, 403, 429] {
            #expect(!CodexAuthStore.isUsageLimit(status: status, body: Data(#"{"error":{"type":"rate_limit_error"}}"#.utf8), headers: ["retry-after": "15"]))
            #expect(CodexAuthStore.isUsageLimit(status: status, body: Data(#"{"error":{"code":"usage_limit_reached"}}"#.utf8), headers: [:]))
        }
    }

    @Test("Codex sticky state, revocation and independent windows survive out-of-order results")
    func codexStateIsolation() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CodexAuthStore(fileURL: dir.appendingPathComponent("auth.json"), homeDirectory: dir)
        let now: Int64 = 10_000
        let healthy = CodexQuotaSnapshot(planType: "plus", primaryUsedPercent: 5, secondaryUsedPercent: 3, secondaryResetAt: now + 6000, lastUpdated: now)
        for id in ["first", "second", "free"] {
            let auth = CodexAuthData(accessToken: UUID().uuidString, refreshToken: "", accountId: id)
            try store.upsertAccount(auth: auth, quota: id == "free" ? CodexQuotaSnapshot(planType: "free") : healthy)
        }
        store.recordSuccess(accountId: "free", now: now)
        store.recordSuccess(accountId: "second", now: now)
        #expect(store.activeAccountId() == "first")
        store.recordRateLimit(accountId: "first", resetAt: now + 90, error: "limit", now: now)
        store.recordSuccess(accountId: "first", quotaUpdate: healthy, now: now + 1)
        let blocked = try #require(store.loadAccounts().first)
        #expect(blocked.lastError == "limit")
        #expect(blocked.isQuotaExhausted(now: now + 1))
        #expect(!blocked.isQuotaExhausted(now: now + 91))
        #expect(store.activeAccountId() == "second")
        store.recordAuthError(accountId: "second", error: "token_revoked")
        store.recordSuccess(accountId: "second", quotaUpdate: healthy, now: now + 2)
        store.updateQuota(accountId: "second", quota: healthy, now: now + 3)
        #expect(store.loadAccounts().first(where: { $0.id == "second" })?.isAuthRevoked == true)
        let pool = dir.appendingPathComponent("codex_accounts.json")
        let backup = dir.appendingPathComponent("codex_accounts.backup.json")
        let bad = Data("{".utf8)
        try bad.write(to: pool)
        try store.removeAccount(id: "first")
        // Decode the primary directly: loadAccounts() could silently fall back to the backup.
        let healed = try JSONDecoder().decode(CodexAccountsDatabase.self, from: Data(contentsOf: pool))
        #expect(healed.accounts.map(\.id).sorted() == ["free", "second"])

        try bad.write(to: pool)
        try Data("[".utf8).write(to: backup)
        #expect(throws: Error.self) { try store.removeAccount(id: "second") }
        #expect(try Data(contentsOf: pool) == bad)
    }

    @Test("Codex reasoning summary is opt-in in both translators")
    func codexSummaryOptions() {
        for option in ["auto", "concise", "detailed", "none", ""] {
            let body: [String: Any] = ["messages": [], "reasoning": ["summary": option]]
            let model = "gpt-6.3-astra"
            for payload in [CodexTranslators.anthropicToCodexResponses(body, resolvedModel: model), CodexTranslators.openAIToCodexResponses(body, resolvedModel: model)] {
                let requested = (payload["reasoning"] as? [String: String])?["summary"]
                #expect(requested == (["none", ""].contains(option) ? nil : option))
            }
        }
    }

    @Test("Account refresh cannot overwrite reimport; corrupt vault, stats, Pi or rc are not replaced")
    func defensivePersistence() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: dir) }
        let file = dir.appendingPathComponent("accounts.json")
        let store = AccountStore(fileURL: file)
        let old = ManagedAccount(email: "fixture@example.invalid", token: OAuthTokenData(accessToken: UUID().uuidString, refreshToken: UUID().uuidString))
        try store.upsert(old)
        let replacement = UUID().uuidString
        _ = try store.importNamedEntries([.init(email: old.email, name: nil, refreshToken: replacement)])
        try store.mergeExisting([old])
        let current = try store.updateToken(accountId: old.id, email: old.email, token: old.token)
        #expect(current.accounts.first?.token.refreshToken == replacement)
        #expect(current.accounts.first?.token.accessToken.isEmpty == true)
        let vaultURL = dir.appendingPathComponent("vault.json")
        let vault = CodexVaultStore(fileURL: vaultURL)
        let bad = Data([0xff, 0x7b])
        try bad.write(to: vaultURL)
        #expect(throws: Error.self) { try vault.remove(email: old.email) }
        #expect(throws: Error.self) { try vault.upsert(CodexLoginCredential(email: old.email, password: "")) }
        #expect(try Data(contentsOf: vaultURL) == bad)
        let stats = UsageStatsStore(fileURL: vaultURL)
        #expect(throws: Error.self) { try stats.save(UsageStatsDatabase()) }
        let rc = dir.appendingPathComponent(".zshrc")
        try bad.write(to: rc)
        let bin = dir.appendingPathComponent("bin")
        #expect(throws: Error.self) { try CLIShellWrapperInstaller.install(rcFile: rc, localBinDir: bin) }
        #expect(try Data(contentsOf: rc) == bad)
        try SystemOps.atomicReplace(path: rc.path, data: Data("# test\n".utf8), mode: 0o600)
        try CLIShellWrapperInstaller.install(helperPath: "/tmp/a'b", rcFile: rc, localBinDir: bin)
        let mode = try fm.attributesOfItem(atPath: rc.path)[.posixPermissions] as? NSNumber
        #expect(mode?.intValue == 0o600)
        let models = dir.appendingPathComponent(".pi/agent/models.json")
        try fm.createDirectory(at: models.deletingLastPathComponent(), withIntermediateDirectories: true)
        try bad.write(to: models)
        #expect(throws: Error.self) { try ClientConfigHelper.applyToPi(baseURL: "http://localhost", apiKey: "", defaultModel: "", models: [], homeDirectory: dir) }
        #expect(try Data(contentsOf: models) == bad)
        let gate = file.appendingPathExtension("lock")
        try fm.removeItem(at: gate)
        try fm.createSymbolicLink(at: gate, withDestinationURL: vaultURL)
        #expect(throws: Error.self) { try store.delete(id: old.id) }
    }

    @Test("Pool keeps completed refreshes at timeout and preserves the option terminator")
    func partialPoolResults() throws {
        let accounts = ["fast", "slow"].map { id in
            ManagedAccount(id: id, email: "\(id)@example.invalid", token: OAuthTokenData(accessToken: UUID().uuidString, refreshToken: UUID().uuidString), lastUsed: 42)
        }
        let result = AGYPoolRefresh.collect(accounts, timeout: 1) { account in
            if account.id == "slow" { try? await Task.sleep(nanoseconds: 10_000_000_000) }
            return account
        }
        #expect(result.map(\.id) == ["fast"])
        #expect(result.first?.lastUsed == 42)
        let args = AGYPoolSelector.prepareAgyArguments(from: ["--", "--quiet", "-m", "literal"])
        #expect(args.agyArgs == ["--", "--quiet", "-m", "literal"])
        #expect(!args.quietMeta)
        #expect(args.modelHint == nil)
        let picked = try AGYPoolSelector.selectAccount(selector: "auto", from: [accounts[0]]).get()
        #expect(picked.id == "fast")
    }

    @Test("CLI option boundaries, Keychain framing, profile collision and boolean expiry")
    func cliAndOAuthGuards() throws {
        let args = ["--agent", "--mode=fake", "--add-dir", "--resume=bad", "--", "--model", "ignored", "-i"]
        #expect(CLIWrapperArgBuilder.extractMode(from: args) == nil)
        #expect(CLIWrapperArgBuilder.extractExplicitConversationId(from: args) == nil)
        #expect(CLIWrapperArgBuilder.extractModelAndEffort(from: args).model == nil)
        #expect(!CLIWrapperArgBuilder.hasPromptFlag(args))
        let resumed = CLIWrapperArgBuilder.buildResumeArguments(originalArgs: args, conversationId: "ok", autoContinuePrompt: nil, overrideMode: "plan")
        #expect(resumed == Array(args.prefix(4)) + ["--mode", "plan", "--resume", "ok"] + Array(args.dropFirst(4)))
        #expect(CLICredentialStore.buildSecurityUpdateCommand(encodedValue: "go-keyring-base64:QQ==\nextra").isEmpty)
        #expect(CodexBrowserProfileManager.sanitizedProfileFolderName(for: "a/b") != CodexBrowserProfileManager.sanitizedProfileFolderName(for: "a_b"))
        let body = try JSONSerialization.data(withJSONObject: ["access_token": UUID().uuidString, "expires_in": true])
        #expect(throws: Error.self) { try GoogleAPIClient.parseTokenResponse(body, fallbackRefreshToken: UUID().uuidString) }
    }

    @Test("Codex multi-account pool: PKCE S256, wham/usage & header parsing, sticky ranking, and live HTTP 429 failover")
    func codexMultiAccountPoolFailoverAndPKCE() async throws {
        // 1. RFC 7636 PKCE S256 vector & authorize URL parameters
        let rfcChallenge = CodexPKCESession.computeS256Challenge(for: "dBjftJeZ4CVP-mB92K27uhbUJU1p1r_wW1gFWFOEjXk")
        #expect(rfcChallenge == "E9Melhoa2OwvFrEMTJguCHaoeK1t8URWbuGJSstw-cM")

        let pkce = CodexPKCESession(redirectURI: "http://localhost:1455/auth/callback", state: "st-123")
        let comps = try #require(URLComponents(url: pkce.authorizeURL, resolvingAgainstBaseURL: false))
        let qMap = Dictionary(uniqueKeysWithValues: (comps.queryItems ?? []).map { ($0.name, $0.value ?? "") })
        #expect(qMap["client_id"] == CodexAuthStore.clientID)
        #expect(qMap["redirect_uri"] == "http://localhost:1455/auth/callback")
        #expect(qMap["code_challenge_method"] == "S256")
        #expect(qMap["code_challenge"] == pkce.codeChallenge)
        #expect(qMap["prompt"] == "login")
        #expect(qMap["state"] == "st-123")

        // 2. OAuthLoopbackServer custom `/auth/callback` path round-trip
        let loopback = OAuthLoopbackServer(port: 0, callbackPath: "/auth/callback", redirectHost: "localhost")
        try loopback.start()
        defer { loopback.stop() }
        let waitTask = Task { try await loopback.waitForCode(timeoutSeconds: 10) }
        try await Task.sleep(nanoseconds: 50_000_000)
        // Speculative /favicon.ico must be ignored with 404
        let (_, favResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(loopback.port)/favicon.ico")!)
        #expect((favResp as? HTTPURLResponse)?.statusCode == 404)
        let (_, cbResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(loopback.port)/auth/callback?code=codex-code-77&state=\(loopback.state)")!)
        #expect((cbResp as? HTTPURLResponse)?.statusCode == 200)
        let receivedCode = try await waitTask.value
        #expect(receivedCode == "codex-code-77")

        // 3. wham/usage JSON parsing + automatic window reset unlocking + passive header parsing
        let now: Int64 = 1_800_000_000
        let whamJSON = """
        {
          "account_id": "acct-1",
          "email": "plus1@example.com",
          "plan_type": "plus",
          "rate_limit": {
            "allowed": true,
            "limit_reached": false,
            "primary_window": { "used_percent": 40, "reset_at": \(now + 3600) },
            "secondary_window": { "used_percent": 15, "reset_at": \(now + 86400) }
          }
        }
        """
        let parsedWham = try #require(CodexAuthStore.parseWhamUsageJSON(Data(whamJSON.utf8), now: now))
        #expect(parsedWham.email == "plus1@example.com")
        #expect(parsedWham.quota.planType == "plus")
        #expect(parsedWham.quota.primaryRemainingPercent(now: now) == 60)
        #expect(parsedWham.quota.secondaryRemainingPercent(now: now) == 85)
        #expect(parsedWham.quota.effectiveRemainingPercent(now: now) == 60)
        // Once reset_at passes, primary window resets to 100% automatically
        #expect(parsedWham.quota.primaryRemainingPercent(now: now + 3601) == 100)

        let headerSnap = try #require(CodexAuthStore.parseRateLimitHeaders([
            "x-codex-primary-used-percent": "100",
            "x-codex-primary-reset-after-seconds": "1800",
            "x-codex-secondary-used-percent": "20",
            "x-codex-plan-type": "plus"
        ], existing: nil, now: now))
        #expect(headerSnap.isExhausted(now: now) == true)
        #expect(headerSnap.isExhausted(now: now + 1801) == false)

        // 4. Multi-account store migration, non-destructive import, sticky ranking & pause
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("openag-codex-pool-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp.appendingPathComponent(".codex"), withIntermediateDirectories: true)

        let legacyFile = tmp.appendingPathComponent("codex_auth.json")
        let futureExp = Int64(Date().timeIntervalSince1970) + 7200
        let auth1 = CodexAuthData(accessToken: "tok-1", refreshToken: "rt-1", expiresAt: futureExp, accountId: "acct-1", email: "plus1@example.com")
        let auth2 = CodexAuthData(accessToken: "tok-2", refreshToken: "rt-2", expiresAt: futureExp, accountId: "acct-2", email: "plus2@example.com")
        try JSONEncoder().encode(auth1).write(to: legacyFile)

        let store = CodexAuthStore(fileURL: legacyFile, homeDirectory: tmp)
        #expect(store.loadAccounts().count == 1)
        #expect(store.activeAccountId() == "acct-1")
        store.updateQuota(accountId: "acct-1", quota: CodexQuotaSnapshot(planType: "plus", primaryUsedPercent: 30, secondaryUsedPercent: 20))

        _ = try store.upsertAccount(auth: auth2, quota: CodexQuotaSnapshot(planType: "plus", primaryUsedPercent: 5, secondaryUsedPercent: 5))
        #expect(store.loadAccounts().count == 2)

        // Sticky ranking keeps active PLUS acct-1 first while healthy even if PLUS acct-2 has higher quota (preserves prompt cache)
        #expect(store.rankedCandidateAccounts(forModel: "gpt-6.3-astra").map(\.id) == ["acct-1", "acct-2"])

        // Importing a newer ~/.codex/auth.json for acct-1 must NOT erase acct-2
        let cliJSON = """
        {"tokens":{"access_token":"tok-1-new","refresh_token":"rt-1-new","account_id":"acct-1"}}
        """
        try Data(cliJSON.utf8).write(to: tmp.appendingPathComponent(".codex/auth.json"))
        _ = store.importFromExternalSources()
        #expect(store.loadAccounts().count == 2)

        // Pausing acct-1 immediately promotes acct-2
        try store.setAccountDisabled(id: "acct-1", disabled: true)
        #expect(store.rankedCandidateAccounts().map(\.id) == ["acct-2"])
        try store.setAccountDisabled(id: "acct-1", disabled: false)
        try store.setActiveAccount(id: "acct-1")
        #expect(store.rankedCandidateAccounts().map(\.id) == ["acct-1", "acct-2"])

        // 5. Real HTTP end-to-end 429 failover test via LocalProxyServer
        let mockUpstream = MockCodexFailoverUpstreamServer()
        let upPort = try mockUpstream.start()
        defer { mockUpstream.stop() }

        let proxy = LocalProxyServer(
            config: ProxyConfig(port: 0, defaultTargetId: ProxyConfig.codexTargetId, antigravityEnabled: false, codexEnabled: true),
            codexStore: store,
            codexResponsesURL: URL(string: "http://127.0.0.1:\(upPort)/codex/responses")!
        )
        try proxy.start(port: 0)
        defer { proxy.stop() }

        // Request #1: acct-1 returns 429 -> LocalProxyServer seamlessly fails over to acct-2 and returns 200 OK!
        var req1 = URLRequest(url: URL(string: "http://127.0.0.1:\(proxy.activePort)/v1/messages")!)
        req1.httpMethod = "POST"
        req1.setValue("application/json", forHTTPHeaderField: "Content-Type")
        req1.httpBody = Data("{\"model\":\"gpt-6.3-astra\",\"stream\":false,\"max_tokens\":32,\"messages\":[{\"role\":\"user\",\"content\":\"hello\"}]}".utf8)
        let (respData1, resp1) = try await URLSession.shared.data(for: req1)
        #expect((resp1 as? HTTPURLResponse)?.statusCode == 200)
        let respText1 = String(data: respData1, encoding: .utf8) ?? ""
        #expect(respText1.contains("Rotated to account 2!"))
        #expect(mockUpstream.seenAccountIds == ["acct-1", "acct-2"])
        #expect(proxy.activeCodexSessionCounts() == ["acct-2": 1])

        // Verify store state after automatic rotation: acct-1 in cooldown, acct-2 is now sticky active with passive quota headers
        let afterAccounts = store.loadAccounts()
        let after1 = try #require(afterAccounts.first(where: { $0.id == "acct-1" }))
        let after2 = try #require(afterAccounts.first(where: { $0.id == "acct-2" }))
        #expect(after1.isInCooldown() == true)
        #expect(after1.quota?.primaryRemainingPercent() == 0)
        #expect(store.activeAccountId() == "acct-2")
        #expect(after2.quota?.primaryRemainingPercent() == 88)
        #expect(after2.quota?.secondaryRemainingPercent() == 95)

        // Request #2: must skip cooled-down acct-1 completely and go straight to acct-2!
        let (respData2, resp2) = try await URLSession.shared.data(for: req1)
        #expect((resp2 as? HTTPURLResponse)?.statusCode == 200)
        #expect((String(data: respData2, encoding: .utf8) ?? "").contains("Rotated to account 2!"))
        #expect(mockUpstream.seenAccountIds == ["acct-1", "acct-2", "acct-2"])

        // 6. FREE accounts must be excluded from paid Astra/Sol models and never stay sticky over a recovered PLUS account!
        let freeAuth = CodexAuthData(accessToken: "tok-free", refreshToken: "rt-free", expiresAt: futureExp, accountId: "acct-free", email: "free@example.com")
        let freeAcc = CodexAccount(
            id: "acct-free",
            auth: freeAuth,
            quota: CodexQuotaSnapshot(planType: "free", primaryUsedPercent: 0),
            supportedModels: ["gpt-6-luna", "gpt-5.6-luna"]
        )
        let plusAcc = CodexAccount(
            id: "acct-plus",
            auth: auth1,
            quota: CodexQuotaSnapshot(planType: "plus", primaryUsedPercent: 20, secondaryUsedPercent: 10),
            supportedModels: ["gpt-6.3-astra", "gpt-6-luna"]
        )
        // Even if acct-free was sticky, recovered PLUS wins for both gpt-6-luna and gpt-6.3-astra!
        #expect(CodexAuthStore.rankAccounts([freeAcc, plusAcc], activeAccountId: "acct-free", modelHint: "gpt-6.3-astra").map(\.id) == ["acct-plus"])
        #expect(CodexAuthStore.rankAccounts([freeAcc, plusAcc], activeAccountId: "acct-free", modelHint: "gpt-6-luna").map(\.id) == ["acct-plus", "acct-free"])
        // If PLUS is exhausted, requesting gpt-6.3-astra must NOT fall back to FREE (keeps PLUS so real 429 is returned instead of FREE's 400!)
        let plusExhausted = CodexAccount(
            id: "acct-plus",
            auth: auth1,
            quota: CodexQuotaSnapshot(planType: "plus", allowed: false, limitReached: true, primaryUsedPercent: 100, primaryResetAt: now + 3600),
            cooldownUntil: now + 3600,
            supportedModels: ["gpt-6.3-astra", "gpt-6-luna"]
        )
        #expect(CodexAuthStore.rankAccounts([freeAcc, plusExhausted], activeAccountId: "acct-plus", modelHint: "gpt-6.3-astra", now: now).map(\.id) == ["acct-plus"])

        // 7. Active reset countdown helpers (non-zero & warmed-up accounts vs untouched idle windows)
        let untouched = CodexQuotaSnapshot(planType: "plus", primaryUsedPercent: 0, primaryResetAt: now + 18_000, secondaryUsedPercent: 0, secondaryResetAt: now + 604_800, lastUpdated: now)
        #expect(untouched.activePrimaryResetAt(now: now + 600) == nil)
        #expect(untouched.activeSecondaryResetAt(now: now + 600) == nil)

        let warmedZeroPct = CodexQuotaSnapshot(planType: "plus", primaryUsedPercent: 0, primaryResetAt: now + 15_500, secondaryUsedPercent: 34, secondaryResetAt: now + 420_000, lastUpdated: now)
        #expect(warmedZeroPct.activePrimaryResetAt(now: now + 60) == now + 15_500)
        #expect(warmedZeroPct.activeSecondaryResetAt(now: now + 60) == now + 420_000)

        let partial = CodexQuotaSnapshot(planType: "plus", primaryUsedPercent: 78, primaryResetAt: now + 2100, secondaryUsedPercent: 77, secondaryResetAt: now + 490_000, lastUpdated: now)
        #expect(partial.activePrimaryResetAt(now: now + 60) == now + 2100)
        #expect(partial.activeSecondaryResetAt(now: now + 60) == now + 490_000)

        // 8. Warm-up model selection (latest Sol for Plus/Pro, Luna for Free)
        let paidWithSol = CodexAccount(auth: auth1, quota: CodexQuotaSnapshot(planType: "plus"), supportedModels: ["gpt-6.3-astra", "gpt-6.2-sol", "gpt-6.1-sol", "gpt-6-luna"])
        #expect(CodexAuthStore.warmUpModel(for: paidWithSol) == "gpt-6.2-sol")
        #expect(CodexAuthStore.warmUpModel(for: freeAcc) == "gpt-6-luna")

        // 9. Portable export & universal import round-trip (~/.codex/auth.json compatible + batch)
        let singleExport = try CodexAuthStore.exportSingleAccountJSON(paidWithSol)
        let parsedCLI = try #require(CodexAuthStore.parseCodexCLIAuthData(singleExport))
        #expect(parsedCLI.accessToken == "tok-1")
        #expect(parsedCLI.refreshToken == "rt-1")
        #expect(parsedCLI.accountId == "acct-1")
        let batchExport = try store.exportAllAccountsJSON()
        let importDir = tmp.appendingPathComponent("other-device", isDirectory: true)
        try FileManager.default.createDirectory(at: importDir, withIntermediateDirectories: true)
        let otherStore = CodexAuthStore(fileURL: importDir.appendingPathComponent("codex_auth.json"), homeDirectory: importDir)
        let importedAccounts = try otherStore.importAccounts(from: batchExport)
        #expect(importedAccounts.count == 2)
        #expect(importedAccounts.allSatisfy { $0.normalizedPlan == "PLUS" })
        #expect(otherStore.loadAccounts().count == 2)

        // 10. Offline RFC 6238 TOTP 2FA generator (official RFC 6238 SHA-1 test vector: "12345678901234567890" -> GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ)
        let rfcSecret = "GEZDGNBVGY3TQOJQGEZDGNBVGY3TQOJQ"
        let rfcTotp = try #require(TOTPGenerator.generate(secretBase32: rfcSecret, now: Date(timeIntervalSince1970: 59), period: 30, digits: 6))
        #expect(rfcTotp.code == "287082")
        #expect(rfcTotp.secondsRemaining == 1)

        // 11. Local vault vendor line parsing, 0600 storage & isolated browser profile detection
        let sampleVendor = """
        Header note ignored
        alice@example.com | Pass123! | \(rfcSecret)
        bob@example.com | Secret!9 | \(rfcSecret) | http://127.0.0.1:9999/code?id=bob@example.com (http://127.0.0.1:9999/code?id=bob@example.com)
        """
        let parsedCreds = CodexVaultStore.parseVendorLines(sampleVendor)
        #expect(parsedCreds.count == 2)
        #expect(parsedCreds[0].email == "alice@example.com")
        #expect(parsedCreds[0].password == "Pass123!")
        #expect(parsedCreds[1].emailCodeURL == "http://127.0.0.1:9999/code?id=bob@example.com")

        let vaultURL = tmp.appendingPathComponent("codex_vault.json")
        let vaultStore = CodexVaultStore(fileURL: vaultURL)
        let savedCount = try vaultStore.upsertMany(parsedCreds)
        #expect(savedCount == 2)
        #expect(vaultStore.credential(forEmail: "BOB@EXAMPLE.COM")?.password == "Secret!9")
        let vaultPerms = ((try FileManager.default.attributesOfItem(atPath: vaultURL.path)[.posixPermissions]) as? NSNumber)?.intValue ?? 0
        #expect((vaultPerms & 0o777) == 0o600)

        let profilesRoot = tmp.appendingPathComponent("codex-profiles", isDirectory: true)
        #expect(CodexBrowserProfileManager.hasSavedSession(for: "acct-1", rootURL: profilesRoot) == false)
        let cookiesDir = CodexBrowserProfileManager.profileDirectory(for: "acct-1", rootURL: profilesRoot).appendingPathComponent("Default/Network", isDirectory: true)
        try FileManager.default.createDirectory(at: cookiesDir, withIntermediateDirectories: true)
        try Data("SQLite".utf8).write(to: cookiesDir.appendingPathComponent("Cookies"))
        #expect(CodexBrowserProfileManager.hasSavedSession(for: "acct-1", rootURL: profilesRoot) == true)

        // 12. Revoked (401 token_revoked) accounts are marked unhealthy and excluded in favor of healthy / rate-limited accounts
        let revokedAcc = CodexAccount(
            id: "acct-revoked",
            auth: auth1,
            quota: CodexQuotaSnapshot(planType: "plus", primaryUsedPercent: 40, secondaryUsedPercent: 5),
            lastError: "{\"error\":{\"code\":\"token_revoked\",\"message\":\"Encountered invalidated oauth token\"},\"status\":401}"
        )
        #expect(revokedAcc.isAuthRevoked == true)
        #expect(revokedAcc.isHealthyForUse(now: now) == false)
        // Even when all other accounts are in 5h cooldown, rankAccounts must prefer the valid rate-limited Plus over a revoked 401 account!
        #expect(CodexAuthStore.rankAccounts([revokedAcc, plusExhausted], activeAccountId: "acct-revoked", modelHint: "gpt-6.3-astra", now: now).map(\.id) == ["acct-plus"])
    }

    @Test("Codex prompt caching: deterministic sorted JSON, developer-role system prompt, stable cache keys, sticky turn-state, and cached_tokens SSE")
    func codexPromptCachingAndTelemetry() async throws {
        // 1. Deterministic sorted JSON across repeated calls with multi-key tool_use inputs & nested tool schemas
        let multiTurnBody: [String: Any] = [
            "model": "gpt-6.3-astra",
            "system": [["type": "text", "text": "You are a strict systems engineer."]],
            "tools": [[
                "name": "read_file",
                "description": "Reads lines from a file",
                "input_schema": [
                    "type": "object",
                    "required": ["path"],
                    "properties": [
                        "zebra": ["type": "boolean"],
                        "alpha": ["type": "string"],
                        "path": ["type": "string"],
                        "limit": ["type": "integer"]
                    ]
                ]
            ]],
            "messages": [
                ["role": "user", "content": "Inspect main.swift"],
                ["role": "assistant", "content": [[
                    "type": "tool_use",
                    "id": "call_1",
                    "name": "read_file",
                    "input": ["zebra": true, "path": "/src/main.swift", "limit": 100, "alpha": "ok"]
                ]]],
                ["role": "user", "content": [[
                    "type": "tool_result",
                    "tool_use_id": "call_1",
                    "content": "print(1)"
                ]]]
            ]
        ]

        var serializedBodies: Set<Data> = []
        for _ in 0..<15 {
            let p = CodexTranslators.anthropicToCodexResponses(multiTurnBody, resolvedModel: "gpt-6.3-astra")
            let fc = ((p["input"] as? [[String: Any]]) ?? []).first(where: { ($0["type"] as? String) == "function_call" })
            #expect((fc?["arguments"] as? String) == "{\"alpha\":\"ok\",\"limit\":100,\"path\":\"/src/main.swift\",\"zebra\":true}")
            let d = try JSONSerialization.data(withJSONObject: p, options: [.sortedKeys])
            serializedBodies.insert(d)
        }
        #expect(serializedBodies.count == 1)

        // 2. derivePromptCacheKey stays identical from Turn 1 -> Turn 2 -> Turn 3, differs across sessions/models, and honors headers
        let turn1: [String: Any] = [
            "system": "System rules A",
            "messages": [["role": "user", "content": "Build a compiler"]]
        ]
        let turn2: [String: Any] = [
            "system": "System rules A",
            "messages": [
                ["role": "user", "content": "Build a compiler"],
                ["role": "assistant", "content": "Sure!"],
                ["role": "user", "content": "Start with lexer"]
            ]
        ]
        let otherConv: [String: Any] = [
            "system": "System rules A",
            "messages": [["role": "user", "content": "Write a poem"]]
        ]
        let k1 = CodexTranslators.derivePromptCacheKey(from: turn1, resolvedModel: "gpt-6.3-astra")
        let k2 = CodexTranslators.derivePromptCacheKey(from: turn2, resolvedModel: "gpt-6.3-astra")
        let kOther = CodexTranslators.derivePromptCacheKey(from: otherConv, resolvedModel: "gpt-6.3-astra")
        let kDiffModel = CodexTranslators.derivePromptCacheKey(from: turn1, resolvedModel: "gpt-6.2-sol")
        #expect(k1 == k2)
        #expect(k1 != kOther)
        #expect(k1 != kDiffModel)
        #expect(k1.count == 36) // RFC-4122 UUID format

        let kHdr1 = CodexTranslators.derivePromptCacheKey(from: turn1, headers: ["x-claude-code-session-id": "sess-42"], resolvedModel: "gpt-6.3-astra")
        let kHdr2 = CodexTranslators.derivePromptCacheKey(from: otherConv, headers: ["X-Claude-Code-Session-Id": "sess-42"], resolvedModel: "gpt-6.3-astra")
        #expect(kHdr1 == kHdr2)
        #expect(kHdr1 != k1)

        let kExplicit = CodexTranslators.derivePromptCacheKey(from: ["prompt_cache_key": "custom-key-99", "messages": []], resolvedModel: "gpt-6.3-astra")
        #expect(kExplicit == "custom-key-99")

        // 3. CodexToAnthropicSSEConverter, CodexToOpenAISSEConverter, and CodexResponseAggregator propagate cached_tokens
        let completedEvent = Data("""
        {"type":"response.completed","response":{"id":"resp_cached","usage":{"input_tokens":5000,"input_tokens_details":{"cached_tokens":4200},"output_tokens":120}}}
        """.utf8)
        let textEvent = Data("""
        {"type":"response.output_text.delta","delta":"Cached answer"}
        """.utf8)

        let aConv = CodexTranslators.CodexToAnthropicSSEConverter(requestedModel: "gpt-6.3-astra")
        let aOut = aConv.processEvent(textEvent) + aConv.processEvent(completedEvent) + aConv.finish()
        let deltaEvent = try #require(aOut.first(where: { $0.contains("event: message_delta") }))
        let deltaJSONLine = try #require(deltaEvent.components(separatedBy: "\n").first(where: { $0.hasPrefix("data: ") }))
        let deltaObj = try #require(try JSONSerialization.jsonObject(with: Data(deltaJSONLine.dropFirst(6).utf8)) as? [String: Any])
        let deltaUsage = try #require(deltaObj["usage"] as? [String: Any])
        #expect((deltaUsage["input_tokens"] as? Int) == 800) // 5000 - 4200 (no double-counting!)
        #expect((deltaUsage["cache_read_input_tokens"] as? Int) == 4200)
        #expect((deltaUsage["output_tokens"] as? Int) == 120)

        let oConv = CodexTranslators.CodexToOpenAISSEConverter(requestedModel: "gpt-6.3-astra")
        let oOut = oConv.processEvent(textEvent) + oConv.processEvent(completedEvent) + oConv.finish()
        #expect(oOut.last == "data: [DONE]\n\n")
        #expect(oOut.contains(where: { $0.contains("\"cached_tokens\":4200") }))

        let agg = CodexTranslators.CodexResponseAggregator()
        agg.processEvent(textEvent)
        agg.processEvent(completedEvent)
        let aggAObj = try #require(try JSONSerialization.jsonObject(with: agg.buildAnthropicJSON(requestedModel: "gpt-6.3-astra")) as? [String: Any])
        let aggAUsage = try #require(aggAObj["usage"] as? [String: Any])
        #expect((aggAUsage["input_tokens"] as? Int) == 800)
        #expect((aggAUsage["cache_read_input_tokens"] as? Int) == 4200)
        let aggOObj = try #require(try JSONSerialization.jsonObject(with: agg.buildOpenAIJSON(requestedModel: "gpt-6.3-astra")) as? [String: Any])
        let aggOUsage = try #require(aggOObj["usage"] as? [String: Any])
        #expect(((aggOUsage["prompt_tokens_details"] as? [String: Any])?["cached_tokens"] as? Int) == 4200)

        // 4. End-to-end LocalProxyServer test: sends identical session_id + prompt_cache_key and replays x-codex-turn-state on Turn 2
        let mockUpstream = MockCodexCacheProbeServer()
        let upPort = try mockUpstream.start()
        defer { mockUpstream.stop() }

        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("openag-codex-cache-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

        let codexStore = CodexAuthStore(
            fileURL: tmp.appendingPathComponent("codex_accounts.json"),
            homeDirectory: tmp
        )
        let auth = CodexAuthData(
            accessToken: "tok-cache-test",
            refreshToken: "rt-cache-test",
            expiresAt: Int64(Date().timeIntervalSince1970) + 7200,
            accountId: "acct-cache-1",
            email: "cache@example.com"
        )
        _ = try codexStore.upsertAccount(
            auth: auth,
            quota: CodexQuotaSnapshot(planType: "plus", primaryUsedPercent: 10, secondaryUsedPercent: 5)
        )

        let cfg = ProxyConfig(port: 0, defaultTargetId: ProxyConfig.codexTargetId, antigravityEnabled: false, codexEnabled: true)

        let server = LocalProxyServer(
            config: cfg,
            accounts: [],
            codexStore: codexStore,
            codexResponsesURL: URL(string: "http://127.0.0.1:\(upPort)/backend-api/codex/responses")!
        )
        let logs = LogRecorder()
        server.onRequestLog = { logs.append($0) }
        try server.start(port: 0)
        let proxyPort = server.activePort
        defer { server.stop() }

        func sendTurn(_ messages: [[String: Any]]) async throws -> (Int, String) {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(proxyPort)/v1/messages")!)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let body: [String: Any] = [
                "model": "gpt-6.3-astra",
                "stream": true,
                "max_tokens": 64,
                "system": "Stable system prompt for cache test",
                "messages": messages
            ]
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (data, resp) = try await URLSession.shared.data(for: req)
            return ((resp as? HTTPURLResponse)?.statusCode ?? 0, String(data: data, encoding: .utf8) ?? "")
        }

        let (s1, out1) = try await sendTurn([["role": "user", "content": "Hello turn 1"]])
        #expect(s1 == 200)
        #expect(out1.contains("Turn 1 ok"))
        #expect(server.activeCodexSessionCounts() == ["acct-cache-1": 1])
        try codexStore.upsertAccount(auth: .init(accessToken: "other", refreshToken: "", expiresAt: auth.expiresAt, accountId: "acct-cache-2"),
                                     quota: .init(planType: "pro"), makeActive: true)

        let (s2, out2) = try await sendTurn([
            ["role": "user", "content": "Hello turn 1"],
            ["role": "assistant", "content": "Turn 1 ok"],
            ["role": "user", "content": "Hello turn 2"]
        ])
        #expect(s2 == 200)
        #expect(out2.contains("cache_read_input_tokens"))
        #expect(out2.contains("4096"))

        let captured = mockUpstream.capturedRequests
        try #require(captured.count == 2)
        #expect(!captured[0].sessionId.isEmpty)
        #expect(captured[0].sessionId == captured[1].sessionId)
        #expect(captured[0].promptCacheKey == captured[0].sessionId)
        #expect(captured[1].promptCacheKey == captured[0].sessionId)
        #expect(captured[0].turnState.isEmpty)
        #expect(captured[1].turnState == "sticky-turn-token-v1")
        #expect(logs.last?.cacheReadTokens == 4096)
    }

    @Test("Gemini/Helium translation for Pi & OpenCode: routing, aliases, schema sanitizer, tool images, is_error, tool_choice, SSE errors & usage")
    func geminiHeliumPiAndOpenCodeTranslations() throws {
        // 1. Routing: unsuffixed gemini-helium & orchestrator must NEVER fall through to Codex!
        let cfg = ProxyConfig(port: 8317, defaultTargetId: ProxyConfig.codexTargetId, antigravityEnabled: true, codexEnabled: true)
        #expect(cfg.resolveRoute(for: "gemini-helium").targetId == ProxyConfig.antigravityTargetId)
        #expect(cfg.resolveRoute(for: "gemini-helium-xhigh").targetId == ProxyConfig.antigravityTargetId)
        #expect(cfg.resolveRoute(for: "gemini-4-helium").targetId == ProxyConfig.antigravityTargetId)
        #expect(cfg.resolveRoute(for: "helium").targetId == ProxyConfig.antigravityTargetId)
        #expect(cfg.resolveRoute(for: "gemini-pro-orchestrator").targetId == ProxyConfig.antigravityTargetId)
        #expect(cfg.resolveRoute(for: "gemini-pro-orchestrator[1m]").targetId == ProxyConfig.antigravityTargetId)
        #expect(cfg.resolveRoute(for: "orchestrator-neon").targetId == ProxyConfig.antigravityTargetId)
        #expect(cfg.resolveRoute(for: "gemini-3-flash[1m]").targetId == ProxyConfig.antigravityTargetId)

        // 2. Model/effort resolution strips ag/ and [1m] even on fallback and handles Helium family
        #expect(ProxyTranslators.resolveAntigravityModel("gemini-helium") == "gemini-helium-xhigh")
        #expect(ProxyTranslators.resolveAntigravityModel("ag/gemini-helium", effort: "low") == "gemini-helium-low")
        #expect(ProxyTranslators.resolveAntigravityModel("gemini-4-helium-medium", effort: "xhigh") == "gemini-helium-xhigh")
        #expect(ProxyTranslators.resolveAntigravityModel("ag/gemini-pro-orchestrator[1m]") == "gemini-pro-orchestrator")
        #expect(ProxyTranslators.resolveAntigravityModel("orchestrator-neon") == "gemini-pro-orchestrator-neon")
        #expect(ProxyConfig.normalizeDefaultAntigravityModel("gemini-helium-xhigh") == "gemini-helium")

        // 3. Schema sanitizer: literal unions, null filtering, $ref, dangling required, tuple items, non-string const/enum, objectless top-level params
        let rawToolSchema: [String: Any] = [
            "$schema": "https://json-schema.org/draft/2020-12/schema",
            "type": "object",
            "patternProperties": ["^x-": ["type": "string"]],
            "properties": [
                "path": ["type": "string"],
                "mode": ["anyOf": [["const": "replace", "type": "string"], ["const": "insert", "type": "string"], ["type": ["null"]]]],
                "flag": ["const": true],
                "mixed": ["enum": ["a", "b", NSNull()]],
                "nums": ["enum": [1, 2]],
                "tuple": ["type": "array", "items": [["type": "integer"], ["type": "string"]]],
                "ref_opt": ["$ref": "#/$defs/MyOpt"]
            ],
            "$defs": [
                "MyOpt": ["type": "object", "properties": ["enabled": ["type": "boolean"]]]
            ],
            "required": ["path", "missing_key"]
        ]
        let anthReq = ProxyTranslators.anthropicToAntigravity(body: [
            "tools": [["name": "edit_file", "description": "edit", "input_schema": rawToolSchema]],
            "tool_choice": ["type": "tool", "name": "edit_file"],
            "messages": [
                ["role": "user", "content": "hi"],
                ["role": "assistant", "content": [["type": "tool_use", "id": "tu1", "name": "edit_file", "input": ["path": "/a"]]]],
                ["role": "system", "content": "mid-turn reminder"],
                ["role": "user", "content": [[
                    "type": "tool_result",
                    "tool_use_id": "tu1",
                    "is_error": true,
                    "content": [
                        ["type": "text", "text": "boom"],
                        ["type": "image", "source": ["type": "base64", "media_type": "image/png", "data": "AA=="]]
                    ]
                ]]]
            ]
        ], resolvedModel: "gemini-helium-xhigh", projectId: "p1")
        let inner = try #require(anthReq["request"] as? [String: Any])
        let decl = try #require((((inner["tools"] as? [[String: Any]])?.first?["functionDeclarations"] as? [[String: Any]])?.first))
        let params = try #require(decl["parameters"] as? [String: Any])
        #expect(params["patternProperties"] == nil)
        #expect((params["required"] as? [String]) == ["path"])
        let props = try #require(params["properties"] as? [String: Any])
        let mode = try #require(props["mode"] as? [String: Any])
        #expect((mode["enum"] as? [String]) == ["replace", "insert"])
        #expect((mode["nullable"] as? Bool) == true)
        #expect(((props["flag"] as? [String: Any])?["type"] as? String) == "boolean")
        #expect(((props["flag"] as? [String: Any])?["enum"]) == nil)
        #expect(((props["mixed"] as? [String: Any])?["enum"] as? [String]) == ["a", "b"])
        #expect(((props["nums"] as? [String: Any])?["enum"]) == nil)
        #expect((((props["tuple"] as? [String: Any])?["items"] as? [String: Any])?["type"] as? String) == "integer")
        #expect(((((props["ref_opt"] as? [String: Any])?["properties"] as? [String: Any])?["enabled"] as? [String: Any])?["type"] as? String) == "boolean")

        let tcCfg = try #require((inner["toolConfig"] as? [String: Any])?["functionCallingConfig"] as? [String: Any])
        #expect((tcCfg["mode"] as? String) == "ANY")
        #expect((tcCfg["allowedFunctionNames"] as? [String]) == ["edit_file"])

        // tool_result keeps is_error, attaches image inlineData, and puts functionResponse BEFORE trailing mid-turn system text!
        let contents = try #require(inner["contents"] as? [[String: Any]])
        let lastUserParts = try #require(contents.last?["parts"] as? [[String: Any]])
        let fr = try #require(lastUserParts.first?["functionResponse"] as? [String: Any])
        #expect(((fr["response"] as? [String: Any])?["error"] as? String) == "boom")
        let trailingParts = lastUserParts.drop(while: { $0["functionResponse"] != nil })
        #expect(trailingParts.allSatisfy { $0["functionResponse"] == nil })
        #expect(lastUserParts.contains(where: { $0["inlineData"] != nil }))
        #expect(lastUserParts.contains(where: { ($0["text"] as? String) == "mid-turn reminder" }))

        // Non-empty objectless top-level parameters become type: object
        let objLess = ProxyTranslators.anthropicToAntigravity(body: [
            "tools": [["name": "noop", "input_schema": ["$schema": "https://json-schema.org/draft/2020-12/schema", "additionalProperties": false]]],
            "messages": [["role": "user", "content": ""]]
        ], resolvedModel: "gemini-helium-xhigh", projectId: "p1")
        let noopDecl = try #require(((((objLess["request"] as? [String: Any])?["tools"] as? [[String: Any]])?.first?["functionDeclarations"] as? [[String: Any]])?.first))
        #expect(((noopDecl["parameters"] as? [String: Any])?["type"] as? String) == "object")

        // 4. OpenAI translator: max_completion_tokens: null does NOT shadow max_tokens, tool_choice: none maps to NONE, data URI case-insensitive
        let oaiReq = ProxyTranslators.openAIToAntigravity(body: [
            "max_completion_tokens": NSNull(),
            "max_tokens": 512,
            "tool_choice": "none",
            "tools": [["type": "function", "function": ["name": "t1", "parameters": ["type": "object", "properties": [String: Any]()]]]],
            "messages": [
                ["role": "user", "content": [["type": "text", "text": ""], ["type": "image_url", "image_url": ["url": "DATA:image/png;BASE64,AA=="]]]]
            ]
        ], resolvedModel: "gemini-helium-xhigh", projectId: "p1")
        let oaiInner = try #require(oaiReq["request"] as? [String: Any])
        #expect(((oaiInner["generationConfig"] as? [String: Any])?["maxOutputTokens"] as? Int) == 512)
        #expect((((oaiInner["toolConfig"] as? [String: Any])?["functionCallingConfig"] as? [String: Any])?["mode"] as? String) == "NONE")
        let oaiFirstParts = try #require(((oaiInner["contents"] as? [[String: Any]])?.first?["parts"] as? [[String: Any]]))
        #expect(oaiFirstParts.count == 1)
        #expect(oaiFirstParts[0]["inlineData"] != nil)

        // 5. SSE converters: mid-stream error chunks surface error (never 200 stop), message_start subtracts cache, OpenAI emits usage chunk, SAFETY maps cleanly
        let errChunk = Data("{\"error\":{\"code\":429,\"message\":\"Quota exceeded\"}}".utf8)
        let aErrConv = ProxyTranslators.AnthropicSSEConverter(requestedModel: "gemini-helium")
        let aErrOut = aErrConv.processAntigravityChunk(errChunk) + aErrConv.finish()
        #expect(aErrConv.failedErrorMessage == "Quota exceeded")
        #expect(aErrConv.failedErrorCode == 429)
        #expect(aErrOut.contains(where: { $0.contains("event: error") }))
        #expect(!aErrOut.contains(where: { $0.contains("message_stop") }))

        let oErrConv = ProxyTranslators.OpenAISSEConverter(requestedModel: "gemini-helium")
        let oErrOut = oErrConv.processAntigravityChunk(errChunk) + oErrConv.finish()
        #expect(oErrConv.failedErrorMessage == "Quota exceeded")
        #expect(oErrOut.contains(where: { $0.contains("Quota exceeded") }))
        #expect(!oErrOut.contains(where: { $0.contains("finish_reason") }))

        let okUsageChunk = Data("""
        {"response":{"responseId":"r1","candidates":[{"content":{"parts":[{"functionCall":{"id":"","name":"read_file","args":{"path":"/a"}}}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":500,"cachedContentTokenCount":300,"candidatesTokenCount":40,"thoughtsTokenCount":10}}}
        """.utf8)
        let aOkConv = ProxyTranslators.AnthropicSSEConverter(requestedModel: "gemini-helium")
        let aOkOut = aOkConv.processAntigravityChunk(okUsageChunk) + aOkConv.finish()
        let msgStart = try #require(aOkOut.first(where: { $0.contains("event: message_start") }))
        #expect(msgStart.contains("\"input_tokens\":200"))
        #expect(msgStart.contains("\"cache_read_input_tokens\":300"))
        // Empty functionCall.id replaced with non-empty generated ID
        #expect(!aOkOut.contains(where: { $0.contains("\"id\":\"\"") }))

        let oOkConv = ProxyTranslators.OpenAISSEConverter(requestedModel: "gemini-helium")
        let oOkOut = oOkConv.processAntigravityChunk(okUsageChunk) + oOkConv.finish()
        #expect(oOkOut.contains(where: { $0.contains("\"cached_tokens\":300") && $0.contains("\"reasoning_tokens\":10") }))

        let safetyChunk = Data("{\"response\":{\"candidates\":[{\"finishReason\":\"SAFETY\"}]}}".utf8)
        let anthSafety = try #require(try JSONSerialization.jsonObject(with: ProxyTranslators.antigravityToAnthropicResponse(safetyChunk, requestedModel: "gemini-helium")) as? [String: Any])
        #expect((anthSafety["stop_reason"] as? String) == "refusal")
        let oaiSafety = try #require(try JSONSerialization.jsonObject(with: ProxyTranslators.antigravityToOpenAIResponse(safetyChunk, requestedModel: "gemini-helium")) as? [String: Any])
        #expect((((oaiSafety["choices"] as? [[String: Any]])?.first?["finish_reason"] as? String)) == "content_filter")

        // 6. CodexResponseAggregator captures upstream SSE errors
        let codexAgg = CodexTranslators.CodexResponseAggregator()
        codexAgg.processEvent(Data("{\"type\":\"error\",\"error\":{\"message\":\"Invalid schema\"}}".utf8))
        #expect(codexAgg.failedErrorMessage == "Invalid schema")

        // 7. ClientConfigHelper: Pi gives gemini-helium 1M context; OpenCode includes limit, modalities & variants
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("openag-client-meta-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let sampleCatalog = [
            CatalogModel(id: "gemini-helium", name: "Gemini Helium", providerLabel: "Antigravity", reasoning: true),
            CatalogModel(id: "gemini-4-carbon", name: "Gemini 4 Carbon", providerLabel: "Antigravity", reasoning: true)
        ]
        try ClientConfigHelper.applyToPi(baseURL: "http://127.0.0.1:8317", apiKey: "sk-test", defaultModel: "gemini-helium", models: sampleCatalog, homeDirectory: tmp)
        let piModelsRoot = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: tmp.appendingPathComponent(".pi/agent/models.json"))) as? [String: Any])
        let piList = try #require((((piModelsRoot["providers"] as? [String: Any])?["openag"] as? [String: Any])?["models"] as? [[String: Any]]))
        let piHelium = try #require(piList.first(where: { ($0["id"] as? String) == "gemini-helium" }))
        let piCarbon = try #require(piList.first(where: { ($0["id"] as? String) == "gemini-4-carbon" }))
        #expect((piHelium["contextWindow"] as? Int) == 1_000_000)
        #expect(((piHelium["compat"] as? [String: Any])?["forceAdaptiveThinking"] as? Bool) == true)
        #expect(((piHelium["thinkingLevelMap"] as? [String: Any])?["xhigh"] as? String) == "xhigh")
        #expect(((piCarbon["thinkingLevelMap"] as? [String: Any])?["xhigh"] as? String) == "high")

        try ClientConfigHelper.applyToOpenCode(baseURL: "http://127.0.0.1:8317", apiKey: "sk-test", defaultModel: "gemini-helium", models: sampleCatalog, homeDirectory: tmp)
        let ocRoot = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: tmp.appendingPathComponent(".config/opencode/opencode.json"))) as? [String: Any])
        let ocHel = try #require((((((ocRoot["provider"] as? [String: Any])?["openag"] as? [String: Any])?["models"] as? [String: Any])?["gemini-helium"] as? [String: Any])))
        #expect(((ocHel["limit"] as? [String: Any])?["context"] as? Int) == 1_000_000)
        #expect((((ocHel["modalities"] as? [String: Any])?["input"] as? [String])?.contains("image")) == true)
        #expect((((ocHel["variants"] as? [String: Any])?["xhigh"] as? [String: Any])?["reasoningEffort"] as? String) == "xhigh")
        #expect((((ocHel["variants"] as? [String: Any])?["low"] as? [String: Any])?["reasoningEffort"] as? String) == "low")
    }

    @Test("Quota HTML sanitization, Proto3 zero omission, expired resetTime recovery, and ms timestamp normalization")
    func quotaHTMLSanitizationAndProto3ZeroOmission() throws {
        // 1. HTML GFE 403 page is detected & sanitized without leaking raw markup
        let html403 = Data("<!DOCTYPE html>\n<html lang=en>\n<title>Error 403 (Forbidden)!!1</title><body><p>Your client does not have permission.</p></body></html>".utf8)
        #expect(GoogleAPIClient.isHTMLResponseBody(html403) == true)
        #expect(GoogleAPIClient.isHTMLResponseBody(Data("{\"error\":{\"message\":\"ok\"}}".utf8)) == false)
        let clean403 = GoogleAPIClient.sanitizeHTTPErrorBody(html403, status: 403)
        #expect(!clean403.contains("<!DOCTYPE"))
        #expect(!clean403.contains("<html"))
        #expect(clean403.contains("403"))

        // 2. Proto3 zero-omission in parseQuotaSummary (missing remainingFraction => 0%, boolean rejected)
        let summaryJSON = Data("""
        {
          "groups": [
            {
              "displayName": "Gemini Models",
              "buckets": [
                {"bucketId": "g-5h", "window": "5h", "resetTime": "2030-01-01T00:00:00Z"},
                {"bucketId": "g-7d", "window": "7d", "remainingFraction": 0.42, "resetTime": "2030-01-05T00:00:00Z"},
                {"bucketId": "g-badbool", "window": "1d", "remainingFraction": true, "resetTime": "2030-01-02T00:00:00Z"}
              ]
            }
          ]
        }
        """.utf8)
        let groups = GoogleAPIClient.parseQuotaSummary(summaryJSON)
        #expect(groups.count == 1)
        let b5 = try #require(groups[0].buckets.first(where: { $0.bucketId == "g-5h" }))
        let b7 = try #require(groups[0].buckets.first(where: { $0.bucketId == "g-7d" }))
        #expect(groups[0].buckets.first(where: { $0.bucketId == "g-badbool" }) == nil)
        #expect(b5.percentage == 0)
        #expect(b7.percentage == 42)

        // 3. Proto3 zero-omission in parseFetchAvailableModels (missing remainingFraction with resetTime => 0%)
        let modelsJSON = Data("""
        {
          "models": {
            "gemini-4-neon": {"displayName": "Gemini 4 Neon", "quotaInfo": {"resetTime": "2030-01-01T05:00:00Z"}},
            "gemini-helium": {"displayName": "Gemini Helium", "quotaInfo": {"remainingFraction": 0.85, "resetTime": "2030-01-01T05:00:00Z"}}
          }
        }
        """.utf8)
        let models = GoogleAPIClient.parseFetchAvailableModels(modelsJSON)
        #expect(models.first(where: { $0.name == "gemini-4-neon" })?.percentage == 0)
        #expect(models.first(where: { $0.name == "gemini-helium" })?.percentage == 85)

        // 4. Expired resetTime recovers to 100% in effectivePercentage & primaryWindowPercentages doesn't duplicate 7d into 5h
        let pastNow = Date(timeIntervalSince1970: 1_900_000_000)
        let expiredBucket = QuotaBucket(bucketId: "b5", window: "5h", remainingFraction: 0.0, resetTime: "2020-01-01T00:00:00Z")
        #expect(expiredBucket.effectivePercentage(now: pastNow) == 100)
        let expiredModel = ModelQuota(name: "gemini-4-neon", percentage: 0, resetTime: "2020-01-01T00:00:00Z")
        #expect(expiredModel.effectivePercentage(now: pastNow) == 100)

        let only7dAcc = ManagedAccount(
            email: "only7d@example.com",
            token: OAuthTokenData(accessToken: "a", refreshToken: "r", expiresIn: 3600, expiryTimestamp: 1_900_000_000_000),
            quota: AccountQuota(
                quotaGroups: [
                    QuotaGroup(displayName: "Gemini Models", buckets: [
                        QuotaBucket(bucketId: "b7", window: "7d", remainingFraction: 0.65, resetTime: "2035-01-01T00:00:00Z")
                    ])
                ]
            )
        )
        #expect(only7dAcc.token.normalizedExpiryTimestamp == 1_900_000_000)
        let wins = only7dAcc.primaryWindowPercentages(now: pastNow)
        #expect(wins.window5h == nil)
        #expect(wins.weekly7d == 65)
        #expect(only7dAcc.supportsModel("gemini-4-helium[1m]") == true)
    }

    @Test("AccountStore mergeExisting protects against stale/errored overwrites and rotated refresh tokens")
    func accountStoreMergeGuardsStaleAndPartialRefreshes() throws {
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("openag-merge-\(UUID().uuidString).json")
        defer { try? FileManager.default.removeItem(at: tmp) }
        let store = AccountStore(fileURL: tmp)

        let freshQuota = AccountQuota(
            models: [ModelQuota(name: "gemini-4-neon", percentage: 80)],
            quotaGroups: [QuotaGroup(displayName: "Gemini Models", buckets: [QuotaBucket(bucketId: "5h", window: "5h", remainingFraction: 0.8, resetTime: "")])],
            subscriptionTier: "g1-pro-tier",
            isTrial: false,
            lastUpdated: 2000
        )
        let initial = ManagedAccount(
            id: "acc-1",
            email: "alice@example.com",
            token: OAuthTokenData(accessToken: "at-new", refreshToken: "rt-1", expiresIn: 3600, expiryTimestamp: 9_999_999_999),
            quota: freshQuota,
            lastError: nil
        )
        try store.save(AccountsDatabase(accounts: [initial]))

        // Stale errored refresh with empty quota must NOT wipe fresh healthy quota
        var staleErr = initial
        staleErr.quota = AccountQuota(models: [], quotaGroups: [], isForbidden: true, forbiddenReason: "HTTP 403", lastUpdated: 1500)
        staleErr.lastError = "HTTP 403: transient"
        let afterStale = try store.mergeExisting([staleErr])
        #expect(afterStale.accounts.first?.quota?.quotaGroups.count == 1)
        #expect(afterStale.accounts.first?.lastError == nil)

        // Partial refresh (models present, quotaGroups omitted) must preserve cached quotaGroups
        var partial = initial
        partial.quota = AccountQuota(models: [ModelQuota(name: "gemini-4-neon", percentage: 75)], quotaGroups: [], lastUpdated: 2100)
        let afterPartial = try store.mergeExisting([partial])
        #expect(afterPartial.accounts.first?.quota?.models.first?.percentage == 75)
        #expect(afterPartial.accounts.first?.quota?.quotaGroups.count == 1)
        #expect(afterPartial.accounts.first?.quota?.subscriptionTier == "g1-pro-tier")

        // Mismatched expectedRefreshTokens must reject stale write
        var wrongRT = initial
        wrongRT.quota = AccountQuota(models: [ModelQuota(name: "gemini-4-neon", percentage: 10)], lastUpdated: 3000)
        let afterMismatch = try store.mergeExisting([wrongRT], expectedRefreshTokens: ["acc-1": "rt-old"])
        #expect(afterMismatch.accounts.first?.quota?.models.first?.percentage == 75)

        // parseImportEntries rejects JSON/quote garbage as plain-text emails
        let garbage = Data("{\"junk\": \"bad@email.com\"} 1//validtoken1234567890\n".utf8)
        let parsed = AccountStore.parseImportEntries(from: garbage)
        #expect(parsed.allSatisfy { $0.email == nil })
    }

    @Test("Codex interleaved parallel function calls, sticky Pro->Plus rotation, decimal headers, and hidden models")
    func codexParallelInterleavedToolsAndStickyRotation() throws {
        // 1. Interleaved parallel tool calls in CodexToAnthropicSSEConverter
        let conv = CodexTranslators.CodexToAnthropicSSEConverter(requestedModel: "gpt-6.3-astra")
        var chunks: [String] = []
        let events = [
            "{\"type\":\"response.output_item.added\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"id\":\"fc_1\",\"call_id\":\"call_1\",\"name\":\"read_file\"}}",
            "{\"type\":\"response.output_item.added\",\"output_index\":1,\"item\":{\"type\":\"function_call\",\"id\":\"fc_2\",\"call_id\":\"call_2\",\"name\":\"grep\"}}",
            "{\"type\":\"response.function_call_arguments.delta\",\"item_id\":\"fc_1\",\"output_index\":0,\"delta\":\"{\\\"path\\\":\\\"/a\\\"\"}",
            "{\"type\":\"response.function_call_arguments.delta\",\"item_id\":\"fc_2\",\"output_index\":1,\"delta\":\"{\\\"pattern\\\":\\\"foo\\\"\"}",
            "{\"type\":\"response.function_call_arguments.delta\",\"item_id\":\"fc_1\",\"output_index\":0,\"delta\":\"}\"}",
            "{\"type\":\"response.function_call_arguments.delta\",\"item_id\":\"fc_2\",\"output_index\":1,\"delta\":\"}\"}",
            "{\"type\":\"response.output_item.done\",\"output_index\":0,\"item\":{\"type\":\"function_call\",\"id\":\"fc_1\",\"call_id\":\"call_1\",\"name\":\"read_file\",\"arguments\":\"{\\\"path\\\":\\\"/a\\\"}\"}}",
            "{\"type\":\"response.output_item.done\",\"output_index\":1,\"item\":{\"type\":\"function_call\",\"id\":\"fc_2\",\"call_id\":\"call_2\",\"name\":\"grep\",\"arguments\":\"{\\\"pattern\\\":\\\"foo\\\"}\"}}",
            "{\"type\":\"response.completed\",\"response\":{\"status\":\"completed\",\"usage\":{\"input_tokens\":50,\"output_tokens\":20}}}"
        ]
        for ev in events {
            chunks.append(contentsOf: conv.processEvent(Data(ev.utf8)))
        }
        chunks.append(contentsOf: conv.finish())
        let joined = chunks.joined()
        #expect(joined.contains("\"id\":\"call_1\""))
        #expect(joined.contains("\"id\":\"call_2\""))
        #expect(joined.contains("\\\"path\\\":\\\"\\/a\\\"") || joined.contains("\\\"path\\\":\\\"/a\\\""))
        #expect(joined.contains("\\\"pattern\\\":\\\"foo\\\""))
        #expect(joined.contains("\"stop_reason\":\"tool_use\""))

        // 2. response.failed populates failedErrorMessage & failedErrorCode
        let failConv = CodexTranslators.CodexToAnthropicSSEConverter(requestedModel: "gpt-6.3-astra")
        _ = failConv.processEvent(Data("{\"type\":\"response.failed\",\"response\":{\"error\":{\"code\":\"usage_limit_reached\",\"message\":\"5h limit hit\"}}}".utf8))
        #expect(failConv.failedErrorCode == "usage_limit_reached")
        #expect(failConv.failedErrorMessage == "5h limit hit")

        // 3. Decimal rate-limit header + expired window reset (must NOT inherit old 100%)
        let now: Int64 = 1_800_000_000
        let expiredExisting = CodexQuotaSnapshot(
            planType: "plus",
            limitReached: true,
            primaryUsedPercent: 100,
            primaryResetAt: now - 300,
            secondaryUsedPercent: 20,
            secondaryResetAt: now + 86_400
        )
        let parsedHeaders = CodexAuthStore.parseRateLimitHeaders(
            ["x-codex-secondary-used-percent": "25.5", "x-codex-plan-type": "plus"],
            existing: expiredExisting,
            now: now
        )
        #expect(parsedHeaders?.primaryUsedPercent == nil)
        #expect(parsedHeaders?.secondaryUsedPercent == 26)

        // 4. Permanent account JSON 403 vs HTML WAF 403 + detail unwrap
        let json403 = Data("{\"error\":{\"code\":\"account_deactivated\",\"message\":\"deactivated\"}}".utf8)
        let html403 = Data("<!DOCTYPE html><html>Cloudflare challenge</html>".utf8)
        #expect(CodexAuthStore.isPermanentAccountError(status: 403, body: json403, headers: ["content-type": "application/json"]) == true)
        #expect(CodexAuthStore.isPermanentAccountError(status: 403, body: html403, headers: ["content-type": "text/html"]) == false)
        let detailLimit = Data("{\"detail\":{\"type\":\"usage_limit_reached\",\"resets_in_seconds\":1200}}".utf8)
        #expect(CodexAuthStore.parseRateLimitErrorResetAt(body: detailLimit, headers: [:], now: now) == now + 1200)

        // 5. parseSupportedModelSlugsJSON includes hidden API-supported models
        let modelsJSON = Data("""
        {"models":[
          {"slug":"gpt-6.3-astra","visibility":"list","supported_in_api":true},
          {"slug":"gpt-6.2-sol","visibility":"hidden","supported_in_api":true},
          {"slug":"legacy-ui-only","visibility":"list","supported_in_api":false}
        ]}
        """.utf8)
        let slugs = CodexAuthStore.parseSupportedModelSlugsJSON(modelsJSON)
        #expect(Set(slugs) == Set(["gpt-6.3-astra", "gpt-6.2-sol"]))
    }

    @Test("Proxy schema sanitization, cross-protocol parallel tools & usage, and non-destructive client config merge")
    func proxySchemaSanitizationCrossProtocolAndClientMerge() throws {
        // 1. sanitizeSchemaForGemini handles allOf, scalar null, nullable union, bare array, enum type
        let rawSchema: [String: Any] = [
            "allOf": [
                ["type": "object", "properties": ["a": ["type": ["string", "null"]], "b": ["type": "array"], "c": ["enum": ["x", "y"]]], "required": ["a"]],
                ["properties": ["d": ["type": "null"]], "required": ["c"]]
            ]
        ]
        let sanitized = try #require(ProxyTranslators.sanitizeSchemaForGemini(rawSchema) as? [String: Any])
        let props = try #require(sanitized["properties"] as? [String: [String: Any]])
        #expect((props["a"]?["type"] as? String) == "string")
        #expect((props["a"]?["nullable"] as? Bool) == true)
        #expect(((props["b"]?["items"] as? [String: Any])?["type"] as? String) == "string")
        #expect((props["c"]?["type"] as? String) == "string")
        #expect((props["d"]?["nullable"] as? Bool) == true)
        #expect((props["d"]?["type"] as? String) != "null")
        let req = Set((sanitized["required"] as? [String]) ?? [])
        #expect(req == Set(["a", "c"]))

        // 2. OpenAIToAnthropicSSEConverter parallel tool calls without `index` + `delta.reasoning`
        let o2a = ProxyTranslators.OpenAIToAnthropicSSEConverter(requestedModel: "deepseek-v4-pro")
        let s1 = o2a.processOpenAIChunk(Data("{\"id\":\"1\",\"choices\":[{\"delta\":{\"reasoning\":\"think\",\"tool_calls\":[{\"id\":\"tc_a\",\"function\":{\"name\":\"fnA\",\"arguments\":\"{\\\"x\\\":1}\"}}]}}]}".utf8)).joined()
        let s2 = o2a.processOpenAIChunk(Data("{\"id\":\"1\",\"choices\":[{\"delta\":{\"tool_calls\":[{\"id\":\"tc_b\",\"function\":{\"name\":\"fnB\",\"arguments\":\"{\\\"y\\\":2}\"}}]},\"finish_reason\":\"tool_calls\"}]}".utf8)).joined()
        let sAll = s1 + s2 + o2a.finish().joined()
        #expect(sAll.contains("\"thinking\":\"think\""))
        #expect(sAll.contains("\"id\":\"tc_a\""))
        #expect(sAll.contains("\"id\":\"tc_b\""))
        #expect(sAll.contains("\"stop_reason\":\"tool_use\""))

        // 3. AnthropicToOpenAISSEConverter emits role fallback & trailing usage with cached_tokens
        let a2o = ProxyTranslators.AnthropicToOpenAISSEConverter(requestedModel: "claude-opus-5-5")
        let o1 = a2o.processAnthropicChunk(Data("{\"type\":\"message_start\",\"message\":{\"usage\":{\"input_tokens\":100,\"cache_read_input_tokens\":800,\"cache_creation_input_tokens\":50}}}".utf8)).joined()
        let o2 = a2o.processAnthropicChunk(Data("{\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"Hi\"}}".utf8)).joined()
        let o3 = a2o.processAnthropicChunk(Data("{\"type\":\"message_delta\",\"delta\":{\"stop_reason\":\"end_turn\"},\"usage\":{\"output_tokens\":25}}".utf8)).joined()
        let oAll = o1 + o2 + o3 + a2o.finish().joined()
        #expect(oAll.contains("\"prompt_tokens\":950"))
        #expect(oAll.contains("\"completion_tokens\":25"))
        #expect(oAll.contains("\"cached_tokens\":800"))

        // 4. ClientConfigHelper preserves user's pre-existing enabled_providers & enabledModels
        let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("openag-merge-cfg-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmp) }
        let ocDir = tmp.appendingPathComponent(".config/opencode", isDirectory: true)
        let piDir = tmp.appendingPathComponent(".pi/agent", isDirectory: true)
        try FileManager.default.createDirectory(at: ocDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: piDir, withIntermediateDirectories: true)
        try Data("{\"enabled_providers\":[\"anthropic\",\"custom\"]}".utf8).write(to: ocDir.appendingPathComponent("opencode.json"))
        try Data("{\"enabledModels\":[\"anthropic/*\"]}".utf8).write(to: piDir.appendingPathComponent("settings.json"))

        let models = [CatalogModel(id: "gemini-helium", name: "Gemini Helium", providerLabel: "Antigravity", reasoning: true)]
        try ClientConfigHelper.applyToOpenCode(baseURL: "http://127.0.0.1:8317", apiKey: "sk-test", defaultModel: "gemini-helium", models: models, homeDirectory: tmp)
        try ClientConfigHelper.applyToPi(baseURL: "http://127.0.0.1:8317", apiKey: "sk-test", defaultModel: "gemini-helium", models: models, homeDirectory: tmp)

        let ocObj = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: ocDir.appendingPathComponent("opencode.json"))) as? [String: Any])
        let ocEnabled = (ocObj["enabled_providers"] as? [String]) ?? []
        #expect(ocEnabled == ["anthropic", "custom", "openag"])

        let piObj = try #require(try JSONSerialization.jsonObject(with: Data(contentsOf: piDir.appendingPathComponent("settings.json"))) as? [String: Any])
        let piEnabled = (piObj["enabledModels"] as? [String]) ?? []
        #expect(piEnabled == ["anthropic/*", "openag/*"])

        // 5. ProxyConfig routes gemini-helium & strips [1m] for custom providers
        let custom = CustomAPIProvider(id: "skd", name: "SKD", protocolKind: .anthropic, baseURL: "https://example.com", apiKey: "k", defaultModel: "claude-opus-5-5", models: ["claude-opus-5-5"], enabled: true)
        let cfg = ProxyConfig(defaultTargetId: ProxyConfig.antigravityTargetId, antigravityEnabled: true, codexEnabled: true, providers: [custom])
        let route1m = cfg.resolveRoute(for: "claude-opus-5-5[1m]")
        #expect(route1m.targetId == "skd" && route1m.mappedModel == "claude-opus-5-5[1m]")
        let routeHelium = cfg.resolveRoute(for: "gemini-helium")
        #expect(routeHelium.targetId == ProxyConfig.antigravityTargetId && routeHelium.mappedModel == "gemini-helium")
    }

    @Test("Stats reader overflow safety, Analytics DST/weekly buckets, ANSIStreamStripper, and Kitty input")
    func statsReaderOverflowSafetyAndAnalyticsDSTBuckets() throws {
        // 1. Malformed protobuf with huge length varint (0xFFFFFFFFFFFFFFFF) must never trap
        let malformed = Data([0x0A, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0xFF, 0x01, 0x01, 0x02])
        #expect(AntigravityCLIStatsReader.parseGenMetadataBlob(
            malformed, dbId: "d", rowIdx: 0, providerLabel: "agy CLI", endpointTag: "agy-cli",
            stepTimestamps: [:], responseTimestamps: [:], fallbackTimestamp: 1_800_000_000
        ) == nil)
        #expect(AntigravityCLIStatsReader.normalizeDisplayLabelToSlug("Gemini 4 Helium") == "gemini-helium")

        // 2. UsageEvent.parseModelAndEffort strips codex/, [1m], and parses (Extra High)
        let p1 = UsageEvent.parseModelAndEffort("codex/gpt-6.3-astra (Extra High)")
        #expect(p1.baseModel == "gpt-6.3-astra" && p1.effort == "xhigh")
        let p2 = UsageEvent.parseModelAndEffort("claude-opus-5-5[1m]")
        #expect(p2.baseModel == "claude-opus-5-5" && p2.effort == nil)

        // 3. UsageAnalytics distinct error buckets, ultra/persistent effort, and `.all` weekly span covering earliest event
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "America/New_York")!
        let now = Date(timeIntervalSince1970: 1_805_000_000)
        let nowSec = Int64(now.timeIntervalSince1970)
        let evs: [UsageEvent] = [
            UsageEvent(timestamp: nowSec - 85 * 86_400, model: "gemini-helium (ultra)", provider: "Antigravity", statusCode: 200, durationMs: 500, inputTokens: 1000, outputTokens: 200),
            UsageEvent(timestamp: nowSec - 300, model: "gemini-4-neon (persistent)", provider: "Antigravity", statusCode: 400, durationMs: 100, error: "bad req"),
            UsageEvent(timestamp: nowSec - 200, model: "gemini-4-neon", provider: "Antigravity", statusCode: 422, durationMs: 100, error: "unprocessable")
        ]
        let snapAll = UsageAnalytics.compute(events: evs, range: .all, now: now, calendar: cal)
        #expect(snapAll.timeBuckets.reduce(0) { $0 + $1.requests } == 3)
        #expect(snapAll.efforts.map(\.level) == ["ultra", "persistent"])
        let errLabels = Set(snapAll.summary.statusBreakdown.filter(\.isError).map(\.label))
        #expect(errLabels == Set(["400 Err", "422 Err"]))
        #expect(UsageAnalytics.humanModelName(for: "gemini-helium") == "Gemini Helium")

        // 4. ANSIStreamStripper handles split CSI/OSC/DCS/charset across chunks
        var stripper = ANSIStreamStripper()
        let outA = stripper.strip("Hello \u{1B}[38;5;")
        let outB = stripper.strip("141mWorld\u{1B}(B\u{1B}]0;title")
        let outC = stripper.strip("text\u{07}!\u{1B}Pdcs\u{1B}\\Done")
        #expect(outA + outB + outC == "Hello World!Done")

        // 5. CLIInputClassifier filters DECRPM/Kitty query replies and recognizes Kitty Enter
        #expect(CLIInputClassifier.classify(Array("\u{1B}[?2026;2$y".utf8)[...]) == .init(hasRealKeystroke: false, hasEnterKey: false))
        #expect(CLIInputClassifier.classify(Array("\u{1B}[?1u".utf8)[...]) == .init(hasRealKeystroke: false, hasEnterKey: false))
        #expect(CLIInputClassifier.classify(Array("\u{1B}[13u".utf8)[...]) == .init(hasRealKeystroke: true, hasEnterKey: true))

        // 6. TUI status bar detects Gemini 4 Helium
        let tuiHelium = CLIQuotaErrorClassifier.parseTUIStatusBarModelAndEffort(from: "auto · Gemini 4 Helium · xhigh")
        #expect(tuiHelium?.model == "gemini-helium" && tuiHelium?.effort == "xhigh")
    }

    private typealias JSONObject = [String: Any]

    private func jsonObject(_ data: Data) throws -> JSONObject {
        try #require(try JSONSerialization.jsonObject(with: data) as? JSONObject)
    }

    private func ssePayloads(_ chunks: [String]) throws -> [JSONObject] {
        try chunks.joined().split(separator: "\n").compactMap { line in
            guard line.hasPrefix("data: "), line != "data: [DONE]" else { return nil }
            return try jsonObject(Data(line.dropFirst(6).utf8))
        }
    }

    // MARK: - Round-2 ProxyTranslators hardening

    @Test("Round-2 ProxyTranslators: reused SSE indices, repeated IDs and cache fallback")
    func round2OpenAIToolStream() throws {
        let converter = ProxyTranslators.OpenAIToAnthropicSSEConverter(requestedModel: "deepseek-reasoner")
        let chunks = [
            #"{"error":null,"usage":{"prompt_tokens":80,"prompt_tokens_details":{"cached_tokens":0},"prompt_cache_hit_tokens":60},"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","function":{"name":"one","arguments":"{\"x\":"}}]},"finish_reason":""}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"b","function":{"name":"two","arguments":"{\"y\":"}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"function":{"arguments":"2}"}}]}}]}"#,
            #"{"choices":[{"delta":{"tool_calls":[{"index":0,"id":"a","function":{"arguments":"1}"}}]},"finish_reason":"tool_calls"}]}"#
        ]
        let output = chunks.flatMap { converter.processOpenAIChunk(Data($0.utf8)) }
        let events = try ssePayloads(output + converter.finish())
        #expect(converter.failedErrorMessage == nil)
        let start = try #require(events.first?["message"] as? JSONObject)
        let usage = try #require(start["usage"] as? [String: Int])
        #expect(usage["input_tokens"] == 20)
        #expect(usage["cache_read_input_tokens"] == 60)
        let blocks = events.compactMap { $0["content_block"] as? JSONObject }
        #expect(blocks.compactMap { $0["id"] as? String } == ["a", "b"])
        let deltas = events.compactMap { $0["delta"] as? JSONObject }
        #expect(deltas.compactMap { $0["partial_json"] as? String } == [#"{"x":1}"#, #"{"y":2}"#])
        #expect(deltas.last?["stop_reason"] as? String == "tool_use")
    }

    @Test("Round-2 ProxyTranslators: constraint-only allOf branches and incompatible Gemini schema keywords")
    func round2GeminiToolSchemas() throws {
        let schema: JSONObject = ["allOf": [
            ["required": ["x"]],
            ["properties": ["x": ["type": "string"]]]
        ] as [JSONObject]]
        let merged = try #require(ProxyTranslators.sanitizeSchemaForGemini(schema) as? JSONObject)
        #expect(merged["type"] as? String == "object")
        #expect(merged["required"] as? [String] == ["x"])
        let params: JSONObject = ["type": "object", "properties": [
            "array": ["type": "array", "items": false, "additionalItems": false, "x-custom": true],
            "union": ["type": ["string", "array"], "items": ["type": "integer"]]
        ] as [String: JSONObject]]
        let request = ProxyTranslators.anthropicToAntigravity(body: [
            "tools": [["name": "probe", "input_schema": params]], "messages": [["role": "user", "content": "go"]]
        ], resolvedModel: "gemini-helium", projectId: "p")
        let inner = try #require(request["request"] as? JSONObject)
        let tools = try #require(inner["tools"] as? [JSONObject])
        let declarations = try #require(tools.first?["functionDeclarations"] as? [JSONObject])
        let sanitized = try #require(declarations.first?["parameters"] as? JSONObject)
        let props = try #require(sanitized["properties"] as? [String: JSONObject])
        let array = try #require(props["array"])
        #expect((array["items"] as? JSONObject)?["type"] as? String == "string")
        #expect(array["additionalItems"] == nil && array["x-custom"] == nil)
        #expect(props["union"]?["type"] as? String == "string")
        #expect(props["union"]?["items"] == nil)
    }

    @Test("Round-2 ProxyTranslators: OpenAI reasoning parameters and deferred system reminders")
    func round2AnthropicToOpenAIRequest() throws {
        let body: JSONObject = ["max_tokens": 512, "temperature": 0.3, "top_p": 0.8, "messages": [
            ["role": "assistant", "content": [["type": "tool_use", "id": "call", "name": "read", "input": JSONObject()]]],
            ["role": "system", "content": "reminder"],
            ["role": "user", "content": [["type": "tool_result", "tool_use_id": "call", "content": "ok"]]]
        ] as [JSONObject]]
        for model in ["o3", "gpt-5"] {
            let request = ProxyTranslators.anthropicRequestToOpenAI(body, model: model, stream: false)
            #expect(request["max_completion_tokens"] as? Int == 512)
            #expect(request["max_tokens"] == nil && request["temperature"] == nil && request["top_p"] == nil)
        }
        let deepseek = ProxyTranslators.anthropicRequestToOpenAI(body, model: "deepseek-reasoner", stream: false)
        let messages = try #require(deepseek["messages"] as? [JSONObject])
        #expect(messages.compactMap { $0["role"] as? String } == ["assistant", "tool", "user"])
        #expect(messages.first?["reasoning_content"] as? String == "")
        #expect(messages.last?["content"] as? String == "reminder")
    }

    @Test("Round-2 ProxyTranslators: Anthropic tool schemas, stable IDs and tool-first user blocks")
    func round2OpenAIToAnthropicRequest() throws {
        let rawID = "call:bad/id!"
        let body: JSONObject = ["temperature": 0.3, "top_p": 0.8, "tools": [
            ["type": "function", "function": ["name": "one", "parameters": NSNull()]],
            ["type": "function", "function": ["name": "two", "parameters": JSONObject()]]
        ] as [JSONObject], "messages": [
            ["role": "assistant", "tool_calls": [["id": rawID, "function": ["name": "one", "arguments": "{}"]]]],
            ["role": "system", "content": "reminder"],
            ["role": "tool", "tool_call_id": rawID, "content": "ok"]
        ] as [JSONObject]]
        func translate() -> JSONObject {
            ProxyTranslators.openAIRequestToAnthropic(body, model: "claude", stream: false)
        }
        let request = translate()
        #expect(request["temperature"] as? Double == 0.3 && request["top_p"] == nil)
        let tools = try #require(request["tools"] as? [JSONObject])
        #expect(tools.count == 2)
        for tool in tools {
            let schema = try #require(tool["input_schema"] as? JSONObject)
            #expect(schema["type"] as? String == "object")
            #expect((schema["properties"] as? JSONObject)?.isEmpty == true)
        }
        func toolID(_ request: JSONObject) throws -> String {
            let messages = try #require(request["messages"] as? [JSONObject])
            let assistant = try #require(messages.first { $0["role"] as? String == "assistant" })
            let blocks = try #require(assistant["content"] as? [JSONObject])
            return try #require(blocks.first?["id"] as? String)
        }
        let id = try toolID(request)
        #expect(id.range(of: "^[a-zA-Z0-9_-]{1,64}$", options: .regularExpression) != nil)
        #expect(try toolID(translate()) == id)
        let messages = try #require(request["messages"] as? [JSONObject])
        #expect(messages.compactMap { $0["role"] as? String } == ["user", "assistant", "user"])
        let parts = try #require(messages.last?["content"] as? [JSONObject])
        #expect(parts.compactMap { $0["type"] as? String } == ["tool_result", "text"])
        #expect(parts.first?["tool_use_id"] as? String == id)
        #expect(parts.last?["text"] as? String == "reminder")
    }

    @Test("Round-2 ProxyTranslators: non-streaming in-band errors and refusal round-trip")
    func round2NonStreamingResponses() throws {
        let error = Data(#"{"error":{"message":"upstream boom"}}"#.utf8)
        for data in [
            ProxyTranslators.openAIResponseToAnthropic(error, requestedModel: "claude"),
            ProxyTranslators.anthropicResponseToOpenAI(error, requestedModel: "gpt-5"),
            ProxyTranslators.antigravityToAnthropicResponse(error, requestedModel: "gemini-helium"),
            ProxyTranslators.antigravityToOpenAIResponse(error, requestedModel: "gemini-helium")
        ] {
            let envelope = try jsonObject(data)
            #expect((envelope["error"] as? JSONObject)?["message"] as? String == "upstream boom")
            #expect(envelope["choices"] == nil && envelope["content"] == nil)
        }
        let filtered = Data(#"{"choices":[{"message":{"content":""},"finish_reason":"content_filter"}]}"#.utf8)
        let anthropic = ProxyTranslators.openAIResponseToAnthropic(filtered, requestedModel: "claude")
        #expect(try jsonObject(anthropic)["stop_reason"] as? String == "refusal")
        let result = try jsonObject(ProxyTranslators.anthropicResponseToOpenAI(anthropic, requestedModel: "gpt-5"))
        #expect((result["choices"] as? [JSONObject])?.first?["finish_reason"] as? String == "content_filter")
    }

    // MARK: - Round-2 CodexBackend hardening

    @Test("Round-2 CodexBackend: auth revocation markers and active cooldown preservation")
    func round2CodexAccountState() throws {
        let auth = CodexAuthData(accessToken: "token", refreshToken: "", accountId: "acct")
        for marker in ["deactivated_workspace", "account_suspended", "invalid_token", "user_deactivated", "HTTP 403"] {
            #expect(CodexAccount(auth: auth, lastError: marker).isAuthRevoked, "\(marker)")
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CodexAuthStore(fileURL: dir.appendingPathComponent("auth.json"), homeDirectory: dir)
        let now: Int64 = 10_000
        try store.upsertAccount(auth: auth)
        store.recordRateLimit(accountId: "acct", resetAt: now + 90, error: "HTTP 429", now: now)
        let healthy = CodexQuotaSnapshot(primaryUsedPercent: 5, lastUpdated: now + 1)
        store.updateQuota(accountId: "acct", quota: healthy, now: now + 1, preserveCooldown: true)
        let account = try #require(store.loadAccounts().first)
        #expect(account.quota == healthy)
        #expect(account.cooldownUntil == now + 90)
        #expect(account.lastError == "HTTP 429")

        // An authoritative usage refresh (preserveCooldown: false) proving recovery clears stale cooldown and non-revoked error.
        let recovered = CodexQuotaSnapshot(allowed: true, limitReached: false, primaryUsedPercent: 0, secondaryUsedPercent: 0, lastUpdated: now + 2)
        store.updateQuota(accountId: "acct", quota: recovered, now: now + 2, preserveCooldown: false)
        let cleared = try #require(store.loadAccounts().first)
        #expect(cleared.cooldownUntil == nil)
        #expect(cleared.lastError == nil)
        #expect(cleared.isHealthyForUse(now: now + 2))
    }

    @Test("Round-2 CodexBackend: decimal quota, independent reset windows and extreme headers")
    func round2CodexQuotaWindows() throws {
        let now: Int64 = 1_800_000_000
        let wham = Data(#"{"rate_limit":{"primary_window":{"used_percent":99.7}}}"#.utf8)
        let parsed = try #require(CodexAuthStore.parseWhamUsageJSON(wham, now: now))
        #expect(parsed.quota.primaryUsedPercent == 100)
        let quota = CodexQuotaSnapshot(limitReached: true, primaryUsedPercent: 99, primaryResetAt: now + 3600,
                                       secondaryUsedPercent: 40, secondaryResetAt: now + 5 * 86400, lastUpdated: now)
        #expect(quota.nextBlockingResetAt(now: now) == now + 3600)
        let headers = ["x-codex-primary-used-percent": "1e20", "x-codex-primary-reset-at": "0",
                       "x-codex-primary-reset-after-seconds": "120"]
        let snapshot = try #require(CodexAuthStore.parseRateLimitHeaders(headers, existing: nil, now: now))
        #expect(snapshot.primaryUsedPercent == 100)
        #expect(snapshot.primaryResetAt == now + 120)
    }

    @Test("Round-2 CodexBackend: contiguous tool JSON across interleaved text and thinking; delta-only aggregation")
    func round2CodexInterleavedToolDeltas() throws {
        let converter = CodexTranslators.CodexToAnthropicSSEConverter(requestedModel: "gpt-5")
        let aggregator = CodexTranslators.CodexResponseAggregator()
        let events = [
            #"{"type":"response.output_item.added","item":{"type":"function_call","id":"fc","call_id":"call","name":"read"}}"#,
            #"{"type":"response.function_call_arguments.delta","item_id":"fc","delta":"{\"x\":"}"#,
            #"{"type":"response.output_text.delta","delta":"hello"}"#,
            #"{"type":"response.reasoning_summary_text.delta","delta":"think"}"#,
            #"{"type":"response.function_call_arguments.delta","item_id":"fc","delta":"42}"}"#
        ]
        var chunks: [String] = []
        for event in events {
            let data = Data(event.utf8)
            chunks += converter.processEvent(data)
            aggregator.processEvent(data)
        }
        let done = Data(#"{"type":"response.output_item.done","item":{"type":"function_call","id":"fc","call_id":"call","name":"read"}}"#.utf8)
        chunks += converter.processEvent(done)
        let payloads = try ssePayloads(chunks + converter.finish())
        let starts = payloads.compactMap { $0["content_block"] as? JSONObject }
        #expect(starts.compactMap { $0["type"] as? String } == ["tool_use", "text", "thinking"])
        let deltas = payloads.compactMap { $0["delta"] as? JSONObject }
        #expect(deltas.compactMap { $0["partial_json"] as? String }.joined() == #"{"x":42}"#)
        #expect(deltas.compactMap { $0["text"] as? String } == ["hello"])
        #expect(deltas.compactMap { $0["thinking"] as? String } == ["think"])

        let response = try jsonObject(aggregator.buildAnthropicJSON(requestedModel: "gpt-5"))
        let blocks = try #require(response["content"] as? [JSONObject])
        #expect(blocks.last?["input"] as? [String: Int] == ["x": 42])
        aggregator.processEvent(Data(#"{"type":"response.cancelled"}"#.utf8))
        #expect(aggregator.failedErrorMessage != nil)
    }

    @Test("Round-2 CodexBackend: OpenAI done-only and argument-less tool events")
    func round2CodexOpenAIToolEvents() throws {
        let converter = CodexTranslators.CodexToOpenAISSEConverter(requestedModel: "gpt-5")
        func calls(_ chunks: [String]) throws -> [JSONObject] {
            try ssePayloads(chunks).flatMap { payload -> [JSONObject] in
                let choices = payload["choices"] as? [JSONObject]
                let delta = choices?.first?["delta"] as? JSONObject
                return delta?["tool_calls"] as? [JSONObject] ?? []
            }
        }
        let done = Data(#"{"type":"response.output_item.done","item":{"type":"function_call","id":"fc1","call_id":"a","name":"read","arguments":"{\"x\":1}"}}"#.utf8)
        let emitted = try calls(converter.processEvent(done))
        #expect(emitted.first?["id"] as? String == "a")
        #expect(emitted.first?["function"] as? [String: String] == ["name": "read", "arguments": #"{"x":1}"#])
        let added = Data(#"{"type":"response.output_item.added","item":{"type":"function_call","id":"fc2","call_id":"b","name":"noop"}}"#.utf8)
        _ = converter.processEvent(added)
        let trailing = try calls(converter.finish())
        #expect(trailing.count == 1)
        #expect(trailing.first?["index"] as? Int == 1)
        #expect((trailing.first?["function"] as? JSONObject)?["arguments"] as? String == "{}")
    }

    @Test("Round-2 CodexBackend: orphan results become user text and interrupted calls get outputs")
    func round2CodexToolPairing() throws {
        let messages: [JSONObject] = [
            ["role": "user", "content": [["type": "tool_result", "tool_use_id": "lost", "content": "prior result"]]],
            ["role": "assistant", "content": [["type": "tool_use", "id": "pending", "name": "read", "input": JSONObject()]]]
        ]
        let request = CodexTranslators.anthropicToCodexResponses(["messages": messages], resolvedModel: "gpt-5")
        let input = try #require(request["input"] as? [JSONObject])
        #expect(input.compactMap { $0["type"] as? String } == ["message", "function_call", "function_call_output"])
        #expect(input.first?["role"] as? String == "user")
        #expect((input.first?["content"] as? [JSONObject])?.first?["text"] as? String == "prior result")
        #expect(input.last?["call_id"] as? String == "pending")
        #expect(input.last?["output"] as? String == "Tool execution interrupted")
    }

    // MARK: - Round-2 AccountStore, GoogleAPIClient, Models & ProxyModels hardening

    @Test("Round-2 AccountStore: confirmed forbidden quota, out-of-order errors and blank refresh tokens")
    func round2AccountRefreshMerging() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = AccountStore(fileURL: dir.appendingPathComponent("accounts.json"))
        let bucket = QuotaBucket(bucketId: "5h", window: "5h", remainingFraction: 0.8, resetTime: "")
        let quota = AccountQuota(models: [ModelQuota(name: "gemini-4-neon", percentage: 80)],
                                 quotaGroups: [QuotaGroup(displayName: "Gemini", buckets: [bucket])], lastUpdated: 100)
        let token = OAuthTokenData(accessToken: "old", refreshToken: "stored", expiryTimestamp: 100)
        let healthy = ManagedAccount(id: "a", email: "a@example.com", token: token, quota: quota)
        try store.upsert(healthy)

        var denied = healthy
        denied.quota = AccountQuota(isForbidden: true, forbiddenReason: "HTTP 403 Forbidden", lastUpdated: 200)
        denied.lastError = "HTTP 403 Forbidden"
        denied.lastErrorAt = 200
        let forbidden = try #require(try store.mergeExisting([denied]).accounts.first)
        #expect(forbidden.quota?.isForbidden == true)
        #expect(forbidden.quota?.models.isEmpty == true && forbidden.quota?.quotaGroups.isEmpty == true)
        let stale = try #require(try store.mergeExisting([healthy]).accounts.first)
        #expect(stale.lastError == denied.lastError && stale.lastErrorAt == 200)
        #expect(stale.quota == denied.quota)

        var failed = healthy
        failed.lastError = "connection lost"
        failed.lastErrorAt = 300
        let freshError = try #require(try store.mergeExisting([failed]).accounts.first)
        #expect(freshError.lastError == failed.lastError && freshError.lastErrorAt == 300)
        #expect(freshError.quota == denied.quota)

        // The expected credential lets a refresh with no replacement token actually merge.
        for (index, blank) in ["", " \t\n"].enumerated() {
            var refreshed = freshError
            refreshed.token = OAuthTokenData(accessToken: "new-\(index)", refreshToken: blank, expiryTimestamp: Int64(400 + index))
            let db = try store.mergeExisting([refreshed], expectedRefreshTokens: [healthy.id: "stored"])
            #expect(db.accounts.first?.token.accessToken == refreshed.token.accessToken)
            #expect(db.accounts.first?.token.refreshToken == "stored")
        }
    }

    @Test("Round-2 AccountStore: duplicate and empty IDs receive distinct UUIDs on upsert and import")
    func round2AccountIdentity() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let imports = dir.appendingPathComponent("imports")
        try FileManager.default.createDirectory(at: imports, withIntermediateDirectories: true)
        let store = AccountStore(fileURL: dir.appendingPathComponent("accounts.json"))
        let token = OAuthTokenData(accessToken: "access", refreshToken: "refresh")
        try store.upsertMany([
            ManagedAccount(id: "taken", email: "original@example.com", token: token),
            ManagedAccount(id: "taken", email: "duplicate@example.com", token: token),
            ManagedAccount(id: "", email: "empty@example.com", token: token)
        ])
        for (index, id) in ["taken", ""].enumerated() {
            let entry: JSONObject = ["id": id, "email": "import\(index)@example.com", "token": ["refresh_token": "rt"]]
            try JSONSerialization.data(withJSONObject: entry).write(to: imports.appendingPathComponent("\(index).json"))
        }
        let result = try store.importFromAntigravityTools(directory: imports)
        #expect(result.imported == 2)
        let accounts = try store.loadChecked().accounts
        #expect(Set(accounts.map(\.id)).count == 5)
        #expect(accounts.first(where: { $0.email == "original@example.com" })?.id == "taken")
        for account in accounts where account.email != "original@example.com" {
            #expect(UUID(uuidString: account.id) != nil)
        }
    }

    @Test("Round-2 GoogleAPIClient and Models: lowest variant owns reset; precise and family-specific quota")
    func round2QuotaModels() throws {
        let payload = Data("""
        {"models":{
          "gemini-broken":false,
          "gemini-4-neon-high":{"displayName":"Neon (High)","quotaInfo":{"remainingFraction":0.8,"resetTime":"2030-01-01T01:00:00Z"}},
          "gemini-4-neon-low":{"displayName":"Neon (Low)","quotaInfo":{"remainingFraction":0.29,"resetTime":"2030-01-01T03:00:00Z"}}
        }}
        """.utf8)
        let models = GoogleAPIClient.parseFetchAvailableModels(payload)
        #expect(models.map(\.name) == ["gemini-4-neon"])
        #expect(models.first?.percentage == 29)
        #expect(models.first?.resetTime == "2030-01-01T03:00:00Z")

        let bucket = QuotaBucket(bucketId: "5h", window: "5h", remainingFraction: 0.29, resetTime: "")
        let claude = QuotaGroup(displayName: "Claude", buckets: [bucket])
        let token = OAuthTokenData(accessToken: "access", refreshToken: "refresh")
        for quota in [AccountQuota(quotaGroups: [claude]), AccountQuota(models: [ModelQuota(name: "claude-opus-5-5", percentage: 29)])] {
            let account = ManagedAccount(email: "a@example.com", token: token, quota: quota)
            #expect(account.effectiveQuotaPercentage(forModelHint: "claude-opus-5-5") == 29)
            #expect(account.effectiveQuotaPercentage(forModelHint: "gemini-4-neon") == 0)
        }
    }

    @Test("Round-2 ProxyModels: collapse Helium variants and honor exact provider and explicit route precedence")
    func round2CatalogPrecedence() {
        let variants = ["gemini-4-helium-xhigh", "gemini-4-helium-disabled", "gemini-4-helium-xhigh-disabled"]
        let quota = AccountQuota(models: variants.map { ModelQuota(name: $0, percentage: 80) })
        let account = ManagedAccount(email: "a@example.com", token: OAuthTokenData(accessToken: "a", refreshToken: "r"), quota: quota)
        let provider = CustomAPIProvider(id: "custom", name: "Custom", baseURL: "https://example.com", defaultModel: "gemini-4-neon")
        var config = ProxyConfig(providers: [provider])
        let catalog = config.catalogModels(accounts: [account])
        #expect(catalog.map(\.id).filter { $0.contains("helium") } == ["gemini-helium"])
        #expect(config.resolveRoute(for: "gemini-4-neon").targetId == provider.id)
        #expect(catalog.filter { $0.id == "gemini-4-neon" }.map(\.providerLabel) == [provider.name])
        config.modelRoutes = [ModelRouteRule(pattern: "gemini-4-neon", targetId: ProxyConfig.codexTargetId)]
        #expect(config.resolveRoute(for: "gemini-4-neon").targetId == ProxyConfig.codexTargetId)
        #expect(config.catalogModels().first { $0.id == "gemini-4-neon" }?.providerLabel == "Codex")
    }

    @Test("Round-2 ClientConfigHelper: refuse corrupt resets and restore pre-proxy client values from backups")
    func round2ClientConfigBackups() throws {
        let home = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: home) }
        let claude = home.appendingPathComponent(".claude/settings.json")
        let openCode = home.appendingPathComponent(".config/opencode/opencode.json")
        let piSettings = home.appendingPathComponent(".pi/agent/settings.json")
        let piModels = home.appendingPathComponent(".pi/agent/models.json")
        let originals = [
            claude: #"{"model":"prior","env":{"ANTHROPIC_API_KEY":"user-key"},"modelPicker":{"options":[]}}"#,
            openCode: #"{"model":"other/prior","provider":{"openag":{"name":"custom"}},"enabled_providers":["other"]}"#,
            piSettings: #"{"defaultProvider":"other","defaultModel":"prior","enabledModels":["other/*"]}"#,
            piModels: #"{"providers":{"openag":{"name":"custom"}}}"#
        ]
        for (url, json) in originals {
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(json.utf8).write(to: url)
        }
        let base = "http://127.0.0.1:8317"
        try ClientConfigHelper.applyToClaudeCode(baseURL: base, apiKey: "test", model: "new", homeDirectory: home)
        try ClientConfigHelper.applyToOpenCode(baseURL: base, apiKey: "test", defaultModel: "new", models: [], homeDirectory: home)
        try ClientConfigHelper.applyToPi(baseURL: base, apiKey: "test", defaultModel: "new", models: [], homeDirectory: home)
        let resets: [(URL, (URL) throws -> Void)] = [
            (claude, ClientConfigHelper.resetClaudeCodeToPro), (openCode, ClientConfigHelper.resetOpenCode),
            (piSettings, ClientConfigHelper.resetPi), (piModels, ClientConfigHelper.resetPi)
        ]
        let bad = Data("{".utf8)
        for (url, reset) in resets {
            let applied = try Data(contentsOf: url)
            let backup = url.deletingPathExtension().appendingPathExtension("openag.bak")
            let original = try #require(originals[url])
            #expect(try Data(contentsOf: backup) == Data(original.utf8))
            try bad.write(to: url)
            #expect(throws: Error.self) { try reset(home) }
            #expect(try Data(contentsOf: url) == bad)
            try applied.write(to: url)
        }
        try ClientConfigHelper.resetClaudeCodeToPro(homeDirectory: home)
        try ClientConfigHelper.resetOpenCode(homeDirectory: home)
        try ClientConfigHelper.resetPi(homeDirectory: home)
        for (url, json) in originals {
            let restored = try jsonObject(Data(contentsOf: url))
            let original = try jsonObject(Data(json.utf8))
            #expect(NSDictionary(dictionary: restored).isEqual(to: original), "\(url.path)")
        }
    }

    // MARK: - Round-2 CLIAutoRotate, AGYPool, StatsReader & UsageStats hardening

    @Test("Round-2 CLIAutoRotate: Unicode case expansion and emoji variation selectors")
    func round2UnicodeQuotaBanners() {
        #expect(CLIQuotaErrorClassifier.extractErrorId(from: "\u{0130} Error ID: aBcD1234.") == "aBcD1234")
        #expect(CLIQuotaErrorClassifier.extractResetHint(from: "\u{0130} Resets in 2h30m.") == "2h30m")
        let warning = CLIQuotaErrorClassifier.classifyPTYOutputDetailed("\u{26A0}\u{FE0F} Verify your account to continue.")
        #expect(warning?.trigger == .verificationRequired)
        let error = CLIQuotaErrorClassifier.classifyPTYOutputDetailed("\u{2716}\u{FE0F} Individual quota reached. Resets in 3h.")
        #expect(error?.trigger == .quotaExhausted(resetHint: "3h"))
    }

    @Test("Round-2 CLIAutoRotate: split row boundaries and repeated escapes inside ANSI strings")
    func round2ANSIStreamBoundaries() {
        var stripper = ANSIStreamStripper()
        let chunks = ["row1", "\u{1B}[2;", "1Hrow2\r", "row3\r", "\nrow4", "\u{1B}[B", "row5"]
        let rows = chunks.map { stripper.strip($0) }.joined()
        #expect(rows == "row1\nrow2\nrow3\nrow4\nrow5")
        let escapes = ["\u{1B}]title\u{1B}", "\u{07}A", "\u{1B}Pdata\u{1B}", "\u{1B}\\B", "\u{1B}\u{1B}[31mC"]
        let text = escapes.map { stripper.strip($0) }.joined()
        #expect(text == "ABC")
    }

    @Test("Round-2 StatsReader and CLIConversationMonitor: protobuf workspace boundaries next to binary fields")
    func round2WorkspaceProtobuf() throws {
        let dbURL = FileManager.default.temporaryDirectory.appendingPathComponent("\(UUID().uuidString).db")
        defer { try? FileManager.default.removeItem(at: dbURL) }
        var db: OpaquePointer?
        let opened = sqlite3_open(dbURL.path, &db)
        defer { sqlite3_close(db) }
        try #require(opened == SQLITE_OK)
        let path = "/tmp/workspace"
        // Field 1 is a path, immediately followed by field 5 (wire type 2), not a path suffix.
        var blob = Data([0x0A, UInt8(path.utf8.count)])
        blob.append(contentsOf: path.utf8)
        blob.append(contentsOf: [0x2A, 0x03, 0xFF, 0x25, 0x00])
        let hex = blob.map { String(format: "%02x", $0) }.joined()
        let sql = "CREATE TABLE trajectory_metadata_blob(data BLOB); INSERT INTO trajectory_metadata_blob VALUES(X'\(hex)');"
        let inserted = sqlite3_exec(db, sql, nil, nil, nil)
        try #require(inserted == SQLITE_OK)
        #expect(CLIConversationMonitor.dbWorkspaceMatch(dbURL, cwd: path) == .matches)
        #expect(CLIConversationMonitor.dbWorkspaceMatch(dbURL, cwd: "/tmp/work") == .mismatches)
    }

    @Test("Round-2 AGYPool: reject blank selectors and show replenished quota after reset")
    func round2PoolSelectionAndReset() {
        let account = ManagedAccount(email: "a@example.com", token: OAuthTokenData(accessToken: "a", refreshToken: "r"))
        let selector = " \t\n"
        let result = AGYPoolSelector.selectAccount(selector: selector, from: [account])
        #expect(result == .failure(.accountNotFound(selector)))
        let bucket = QuotaBucket(bucketId: "5h", window: "5h", remainingFraction: 0, resetTime: "2020-01-01T00:00:00Z")
        let group = QuotaGroup(displayName: "Gemini", buckets: [bucket])
        let now = Date(timeIntervalSince1970: 1_800_000_000)
        #expect(AGYPoolFormatter.formatGroupQuota(group, now: now) == "100%")
    }

    @Test("Round-2 UsageStats: bounded all-time buckets, nearest-rank p95 and provider-scoped Markdown")
    func round2UsageAnalytics() {
        let now: Int64 = 1_800_000_000
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .gmt
        let events = [
            UsageEvent(timestamp: 0, model: "old", provider: "Primary", statusCode: 200, durationMs: 42),
            UsageEvent(timestamp: now - 60, model: "gemini-4-helium-high", provider: "Primary", statusCode: 200, durationMs: 100),
            UsageEvent(timestamp: now - 30, model: "gemini-4-helium-high", provider: "Primary", statusCode: 200, durationMs: 10_000),
            UsageEvent(timestamp: now, model: "other", provider: "Excluded", statusCode: 200, durationMs: 10)
        ]
        let snapshot = UsageAnalytics.compute(events: events, range: .all, providerFilter: "Primary",
                                              now: Date(timeIntervalSince1970: TimeInterval(now)), calendar: calendar)
        #expect(snapshot.timeBuckets.count <= 104)
        #expect(snapshot.timeBuckets.reduce(0) { $0 + $1.requests } == 2)
        #expect(snapshot.summary.totalRequests == 2)
        #expect(snapshot.summary.p95DurationMs == 10_000)
        let markdown = UsageAnalytics.markdownSummary(for: snapshot)
        #expect(markdown.contains("Providers: Primary:"))
        #expect(!markdown.contains("Excluded"))
        #expect(UsageAnalytics.formatTokensPerSec(.greatestFiniteMagnitude) == "1000000000 t/s")
        let parsed = UsageEvent.parseModelAndEffort("gemini-4-helium-high")
        #expect(parsed.baseModel == "gemini-helium" && parsed.effort == "high")
    }

    @Test("SessionAccountBalancer spreads 14 parallel sessions evenly, preserves per-session cache affinity, respects quota weights & tiers, and isolates failover")
    func sessionAccountBalancerAlgorithm() {
        let balancer = SessionAccountBalancer(pinTTL: 1800, activeLoadWindow: 120)
        let t0: TimeInterval = 1_800_000_000
        let fiveAccounts: [SessionAccountBalancer.Candidate] = (1...5).map { i in
            SessionAccountBalancer.Candidate(
                id: "plus-\(i)",
                tierBand: 1000,
                remainingPercent: 100,
                isHealthy: true,
                isPreferred: i == 1,
                sortKey: "plus-\(i)@example.com"
            )
        }
        // Plus a Free account (lower tier) that must never receive load while Plus accounts are healthy.
        let withFree = fiveAccounts + [
            SessionAccountBalancer.Candidate(
                id: "free-1",
                tierBand: 200,
                remainingPercent: 100,
                isHealthy: true,
                isPreferred: false,
                sortKey: "free-1@example.com"
            )
        ]

        // 1. Launching 14 simultaneous sessions fans out 3/3/3/3/2 across the 5 Plus accounts, starting with preferred plus-1.
        var assignedBySession: [String: String] = [:]
        var countsByAccount: [String: Int] = [:]
        for idx in 1...14 {
            let key = "subagent-\(idx)"
            let (ordered, hadPin) = balancer.selectAndReserve(sessionKey: key, candidates: withFree, balanced: true, now: t0)
            #expect(!hadPin)
            let chosen = ordered[0]
            if idx == 1 {
                #expect(chosen == "plus-1")
            }
            #expect(chosen != "free-1")
            balancer.beginAttempt(accountId: chosen, sessionKey: key, now: t0)
            assignedBySession[key] = chosen
            countsByAccount[chosen, default: 0] += 1
        }
        #expect(countsByAccount["free-1"] == nil)
        #expect(countsByAccount.values.sorted() == [2, 3, 3, 3, 3])
        #expect(balancer.activeSessionCounts(now: t0).values.sorted() == [2, 3, 3, 3, 3])

        // Finish turn 1 for all 14 sessions (confirming pins)
        for (key, accId) in assignedBySession {
            balancer.confirmPin(sessionKey: key, accountId: accId, now: t0 + 5)
            balancer.endAttempt(accountId: accId)
        }

        // 2. Turn 2..5: Every single session MUST stick to its exact pinned account (zero prompt-cache cold starts).
        for turn in 2...5 {
            let t = t0 + TimeInterval(turn * 10)
            for idx in 1...14 {
                let key = "subagent-\(idx)"
                let (ordered, hadPin) = balancer.selectAndReserve(sessionKey: key, candidates: withFree, balanced: true, now: t)
                #expect(hadPin)
                #expect(ordered.first == assignedBySession[key])
            }
        }

        // 3. Account plus-1 hits 429 (becomes unhealthy): ONLY sessions pinned to plus-1 move; all others stay pinned!
        let degraded = fiveAccounts.map { c in
            SessionAccountBalancer.Candidate(
                id: c.id,
                tierBand: c.tierBand,
                remainingPercent: c.id == "plus-1" ? 0 : c.remainingPercent,
                isHealthy: c.id != "plus-1",
                isPreferred: c.isPreferred,
                sortKey: c.sortKey
            )
        }
        for idx in 1...14 {
            let key = "subagent-\(idx)"
            let prev = assignedBySession[key]!
            let (ordered, hadPin) = balancer.selectAndReserve(sessionKey: key, candidates: degraded, balanced: true, now: t0 + 60)
            if prev == "plus-1" {
                #expect(!hadPin)
                #expect(ordered.first != "plus-1")
                balancer.confirmPin(sessionKey: key, accountId: ordered[0], now: t0 + 60)
            } else {
                #expect(hadPin)
                #expect(ordered.first == prev)
            }
        }

        // 4. Quota-weighted balancing: an 80% account gets proportionally more new sessions than a 20% account.
        let weighted = SessionAccountBalancer(pinTTL: 1800, activeLoadWindow: 120)
        let unequal = [
            SessionAccountBalancer.Candidate(id: "high", tierBand: 1000, remainingPercent: 80, isHealthy: true, isPreferred: false, sortKey: "a"),
            SessionAccountBalancer.Candidate(id: "low", tierBand: 1000, remainingPercent: 20, isHealthy: true, isPreferred: false, sortKey: "b")
        ]
        var weightedCounts: [String: Int] = [:]
        for i in 1...5 {
            let key = "w-\(i)"
            let (ordered, _) = weighted.selectAndReserve(sessionKey: key, candidates: unequal, balanced: true, now: t0)
            let chosen = ordered[0]
            weighted.beginAttempt(accountId: chosen, sessionKey: key, now: t0)
            weightedCounts[chosen, default: 0] += 1
        }
        // First 2 fill both idle accounts (1 each); remaining 3 weight toward the 80% account (4 vs 1).
        #expect((weightedCounts["high"] ?? 0) > (weightedCounts["low"] ?? 0))
    }

    @Test("LocalProxyServer balances parallel Codex sessions across accounts while keeping multi-turn sessions sticky for cache hits")
    func codexProxySessionLoadBalancingEndToEnd() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CodexAuthStore(fileURL: dir.appendingPathComponent("auth.json"), homeDirectory: dir)
        let futureExp = Int64(Date().timeIntervalSince1970) + 3600
        for id in ["bal-1", "bal-2", "bal-3"] {
            let auth = CodexAuthData(accessToken: "tok-\(id)", refreshToken: "", expiresAt: futureExp, accountId: id, email: "\(id)@example.com")
            try store.upsertAccount(auth: auth, quota: CodexQuotaSnapshot(planType: "plus", primaryUsedPercent: 10, secondaryUsedPercent: 10), makeActive: id == "bal-1")
        }

        let upstream = MockCodexFailoverUpstreamServer()
        let upPort = try upstream.start()
        defer { upstream.stop() }

        let proxy = LocalProxyServer(
            config: ProxyConfig(port: 0, defaultTargetId: ProxyConfig.codexTargetId, antigravityEnabled: false, codexEnabled: true, sessionLoadBalancing: true),
            codexStore: store,
            codexResponsesURL: URL(string: "http://127.0.0.1:\(upPort)/codex/responses")!
        )
        try proxy.start(port: 0)
        defer { proxy.stop() }

        func sendTurn(messages: [[String: Any]]) async throws {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(proxy.activePort)/v1/messages")!)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            let body: [String: Any] = ["model": "gpt-6.3-astra", "stream": false, "max_tokens": 32, "messages": messages]
            req.httpBody = try JSONSerialization.data(withJSONObject: body)
            let (_, resp) = try await URLSession.shared.data(for: req)
            #expect((resp as? HTTPURLResponse)?.statusCode == 200)
        }

        // Turn 1 for 3 distinct subagent conversations -> must fan out across all 3 accounts!
        let convs = ["Agent Alpha task", "Agent Beta task", "Agent Gamma task"]
        for prompt in convs {
            try await sendTurn(messages: [["role": "user", "content": prompt]])
        }
        let turn1Accounts = upstream.seenAccountIds
        #expect(turn1Accounts.count == 3)
        #expect(Set(turn1Accounts) == Set(["bal-1", "bal-2", "bal-3"]))
        #expect(turn1Accounts[0] == "bal-1") // Idle pool honors preferred active account first
        #expect(proxy.activeCodexSessionCounts() == ["bal-1": 1, "bal-2": 1, "bal-3": 1])

        // Turn 2 for each conversation (appending assistant + follow-up user turn) -> MUST hit exact same pinned accounts!
        for prompt in convs {
            try await sendTurn(messages: [
                ["role": "user", "content": prompt],
                ["role": "assistant", "content": "Working on it"],
                ["role": "user", "content": "Continue step 2"]
            ])
        }
        let allSeen = upstream.seenAccountIds
        #expect(allSeen.count == 6)
        #expect(Array(allSeen[3..<6]) == turn1Accounts)

        // Switching config to Sticky mode routes a brand-new conversation to activeAccountId (bal-1) even though bal-1 already has a session.
        proxy.updateConfig(ProxyConfig(port: 0, defaultTargetId: ProxyConfig.codexTargetId, antigravityEnabled: false, codexEnabled: true, sessionLoadBalancing: false))
        try await sendTurn(messages: [["role": "user", "content": "Agent Delta sticky task"]])
        #expect(upstream.seenAccountIds.last == "bal-1")
        #expect(proxy.activeCodexSessionCounts().isEmpty)
    }

    @Test("Overlapping reservations, stale failures, cancellation, retry, TTL and small pin caps")
    func scopedSessionAttempts() throws {
        let b = SessionAccountBalancer(pinTTL: 1800, activeLoadWindow: 120, maxPins: 2)
        let pool = ["a", "b"].map { SessionAccountBalancer.Candidate(id: $0, tierBand: 1000, remainingPercent: 100,
                                                                     isHealthy: true, isPreferred: $0 == "a", sortKey: $0) }
        let first = try #require(b.acquire(sessionKey: "s", candidates: pool, now: 0)?.attempt)
        let second = try #require(b.acquire(sessionKey: "s", candidates: pool, now: 1)?.attempt)
        #expect(b.activeSessionCounts(now: 2000) == ["a": 1])
        b.finish(second, .cancelled, now: 2001)
        #expect(b.activeSessionCounts(now: 2002) == ["a": 1])
        let failure = b.acquire(sessionKey: "s", candidates: pool, now: 2003)
        b.finish(failure?.attempt, .failed, now: 2004)
        let retry = b.acquire(sessionKey: "s", candidates: [pool[1]], retry: true, now: 2005)
        b.finish(retry?.attempt, .succeeded, now: 2006)
        b.finish(first, .succeeded, now: 2007)
        #expect(b.activeSessionCounts(now: 2007) == ["b": 1])
        let old = b.acquire(sessionKey: "s", candidates: pool, now: 2008)
        let newer = b.acquire(sessionKey: "s", candidates: pool, now: 2009)
        b.finish(newer?.attempt, .succeeded, now: 2010)
        b.finish(old?.attempt, .failed, now: 2011)
        #expect(b.activeSessionCounts(now: 2011) == ["b": 1])
        #expect(b.activeSessionCounts(now: 2131).isEmpty)
        #expect(b.selectAndReserve(sessionKey: "s", candidates: pool, balanced: true, now: 2131).hadPriorPin)
        #expect(!b.selectAndReserve(sessionKey: "s", candidates: pool, balanced: true, now: 4000).hadPriorPin)
        b.reset()
        for i in 0..<4 {
            let selection = b.acquire(sessionKey: "\(i)", candidates: pool, now: 4000)
            b.finish(selection?.attempt, .succeeded, now: 4000)
        }
        #expect(b.activeSessionCounts(now: 4000).values.reduce(0, +) == 2)
        b.reset()
        let cancelled = b.acquire(sessionKey: "cancel", candidates: pool, now: 4000)
        b.finish(cancelled?.attempt, .cancelled, now: 4001)
        #expect(b.activeSessionCounts(now: 4001).isEmpty)
        let probe = SessionAccountBalancer.Candidate(id: "limited", tierBand: 1000, remainingPercent: 0, isHealthy: false, isPreferred: true, sortKey: "")
        #expect(b.acquire(sessionKey: "s", candidates: [probe], now: 4002)?.attempt == nil)
        #expect(b.activeSessionCounts(now: 4002).isEmpty)
    }

    @Test("Concurrent acquisition counts conversations, not duplicate in-flight requests")
    func parallelReservations() {
        let b = SessionAccountBalancer()
        let pool = (0..<6).map { SessionAccountBalancer.Candidate(id: String($0), tierBand: 1000, remainingPercent: 100,
                                                                  isHealthy: true, isPreferred: false, sortKey: String($0)) }
        DispatchQueue.concurrentPerform(iterations: 12) { i in
            let a = b.acquire(sessionKey: String(i), candidates: pool)
            b.finish(a?.attempt, .succeeded)
        }
        #expect(b.activeSessionCounts().values.sorted() == [2, 2, 2, 2, 2, 2])
        DispatchQueue.concurrentPerform(iterations: 30) { i in
            let a = b.acquire(sessionKey: "0", candidates: pool)
            b.finish(a?.attempt, i.isMultiple(of: 2) ? .cancelled : .succeeded)
        }
        #expect(b.activeSessionCounts().values.sorted() == [2, 2, 2, 2, 2, 2])
    }

    @Test("Long shared prefixes, tool turns, structured Claude IDs and explicit session headers")
    func cacheIdentity() throws {
        func key(_ content: Any, user: String = "user", headers: [String: String] = [:], append: Bool = false) -> String {
            var messages: [[String: Any]] = [["role": "system", "content": "shared"], ["role": "user", "content": content]]
            if append { messages.append(["role": "tool", "tool_call_id": "new-call", "content": "result"]) }
            return CodexTranslators.derivePromptCacheKey(from: ["metadata": ["user_id": user], "messages": messages], headers: headers, resolvedModel: "astra")
        }
        let common = String(repeating: "same prefix ", count: 1000)
        #expect(key(common + "a") != key(common + "b"))
        #expect(key("task") == key([["type": "text", "text": "task"]], append: true))
        #expect(key("task") != key("task", user: "other"))
        #expect(key([["type": "tool_result", "tool_use_id": "id", "content": "abc"]]) != key([["type": "tool_result", "tool_use_id": "id", "content": "xyz"]]))
        let uid = #"{"device_id":"one","session_id":"abcd"}"#
        #expect(key("a", user: uid) == key("b", user: uid))
        for h in ["X-Pi-Session-Id", "X-OpenCode-Session", "X-Claude-Code-Session-Id", "Session_Id"] {
            #expect(key("a", headers: [h: "id"]) == key("b", headers: [h: "id"]))
            #expect(key("a", headers: [h: "id"]) != key("a", headers: [h: "id", "x-subagent-id": "child"]))
        }
        let config = try JSONDecoder().decode(ProxyConfig.self, from: Data("{}".utf8))
        #expect(config.sessionLoadBalancing)
    }

    @Test("Concurrent quota writes, fresh backup, recovery, removal and paused candidate revalidation")
    func codexWriteOrdering() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CodexAuthStore(fileURL: dir.appendingPathComponent("auth.json"), homeDirectory: dir)
        let now = Int64(Date().timeIntervalSince1970)
        for i in 0..<6 {
            try store.upsertAccount(auth: .init(accessToken: "tok-\(i)", refreshToken: "", expiresAt: now + 3600, accountId: String(i)), quota: .init(planType: "plus", lastUpdated: now))
        }
        DispatchQueue.concurrentPerform(iterations: 24) { i in
            store.recordSuccess(accountId: String(i % 6), quotaUpdate: .init(primaryUsedPercent: i, lastUpdated: now), now: now)
        }
        #expect(store.loadAccounts().compactMap { $0.quota?.primaryUsedPercent }.sorted() == Array(18...23))
        #expect(store.loadAccounts().allSatisfy { $0.lastUsed == now && $0.normalizedPlan == "PLUS" })
        let candidate = try #require(store.loadAccounts().first)
        try store.setAccountDisabled(id: candidate.id, disabled: true)
        let staleAuth = try? await store.proxyAuth(for: candidate, model: "astra")
        #expect(staleAuth == nil)
        store.recordSuccess(accountId: "5", now: now + 1)
        try Data("{".utf8).write(to: store.accountsFileURL)
        #expect(store.loadAccounts().count == 6)
        #expect(store.loadAccounts().first?.disabled == true)
        store.recordSuccess(accountId: "5", now: now + 2)
        let healed = try JSONDecoder().decode(CodexAccountsDatabase.self, from: Data(contentsOf: store.accountsFileURL))
        #expect(healed.accounts.last?.lastUsed == now + 2)
        try store.removeAccount(id: "5")
        store.recordRateLimit(accountId: "1", resetAt: now + 90, error: "limit", now: now + 3)
        store.updateQuota(accountId: "1", quota: .init(primaryUsedPercent: 2, lastUpdated: now + 3), now: now + 3)
        #expect(store.loadAccounts()[1].isInCooldown(now: now + 4))
        try Data("{".utf8).write(to: store.accountsFileURL)
        #expect(store.loadAccounts().count == 5)
        #expect(store.loadAccounts()[1].isInCooldown(now: now + 4))
    }

    @Test("Antigravity second-pass 429 retry pins a single paid account and clears failed reservations")
    func antigravityRetry() async throws {
        let upstream = MockOpenAIUpstreamServer()
        let port = try upstream.start()
        defer { upstream.stop() }
        let model = "gemini-4-hydrogen"
        let token = OAuthTokenData(accessToken: "fixture", refreshToken: "test", expiryTimestamp: Int64(Date().timeIntervalSince1970) + 3600)
        let paid = ManagedAccount(id: "paid", email: "paid@example.invalid", token: token,
                                  quota: .init(models: [.init(name: model, percentage: 3)], subscriptionTier: "PRO"))
        let free = ManagedAccount(id: "free", email: "free@example.invalid", token: token,
                                  quota: .init(models: [.init(name: model, percentage: 100)], subscriptionTier: "FREE"))
        let dir = try sandbox()
        defer { try? FileManager.default.removeItem(at: dir) }
        let proxy = LocalProxyServer(config: .init(port: 0, defaultTargetId: ProxyConfig.antigravityTargetId, codexEnabled: false),
                                     accounts: [paid], codexStore: try pool(dir), antigravityEndpoint: URL(string: "http://127.0.0.1:\(port)/ag-test")!)
        try proxy.start(port: 0)
        defer { proxy.stop() }
        func send(_ text: String, stream: Bool = false) async throws -> Int {
            var request = URLRequest(url: URL(string: "http://127.0.0.1:\(proxy.activePort)/v1/messages")!)
            request.httpMethod = "POST"
            request.httpBody = Data("""
            {"model":"\(model)","stream":\(stream),"messages":[{"role":"user","content":"\(text)"}]}
            """.utf8)
            let (_, response) = try await URLSession.shared.data(for: request)
            return (response as? HTTPURLResponse)?.statusCode ?? 0
        }
        let first = try await send("retry")
        #expect(first == 200)
        #expect(upstream.agRequests == 2)
        #expect(proxy.activeAntigravitySessionCounts() == ["paid": 1])
        proxy.updateAccounts([free, paid])
        let second = try await send("other", stream: true)
        #expect(second == 200)
        #expect(proxy.activeAntigravitySessionCounts() == ["paid": 2])
        proxy.updateAccounts([free])
        let failure = try await send("reject")
        #expect(failure == 403)
        #expect(proxy.activeAntigravitySessionCounts().isEmpty)
    }

    @Test("Parallel Codex turns cannot roll back routing state; a truncated 200 cannot commit a token")
    func turnStateOrdering() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = CodexAuthStore(fileURL: dir.appendingPathComponent("auth.json"), homeDirectory: dir)
        try store.upsertAccount(auth: .init(accessToken: "a", refreshToken: "", expiresAt: Int64(Date().timeIntervalSince1970) + 3600, accountId: "only"))
        let upstream = MockCodexCacheProbeServer()
        let port = try upstream.start()
        defer { upstream.stop() }
        let proxy = LocalProxyServer(config: .init(port: 0, defaultTargetId: ProxyConfig.codexTargetId, antigravityEnabled: false),
                                     codexStore: store, codexResponsesURL: URL(string: "http://127.0.0.1:\(port)/test")!)
        try proxy.start(port: 0)
        defer { proxy.stop() }
        @Sendable func send(_ key: String) async throws -> Int {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(proxy.activePort)/v1/chat/completions")!)
            req.httpMethod = "POST"
            req.httpBody = Data("""
            {"model":"gpt-6.3-astra","prompt_cache_key":"\(key)","messages":[{"role":"user","content":"test"}]}
            """.utf8)
            let (_, response) = try await URLSession.shared.data(for: req)
            return (response as? HTTPURLResponse)?.statusCode ?? 0
        }
        async let slow = send("race")
        for _ in 0..<100 where upstream.capturedRequests.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        let second = try await send("race")
        upstream.releaseSlowTurn.signal()
        let first = try await slow
        #expect(first == 200 && second == 200)
        _ = try await send("race")
        #expect(upstream.capturedRequests.last?.turnState == "sticky-turn-token-v2")
        let status = try await send("truncated")
        #expect(status == 502)
        #expect(proxy.activeCodexSessionCounts() == ["only": 1])
        _ = try await send("truncated")
        #expect(upstream.capturedRequests.last?.turnState == "")
        proxy.stop()
        #expect(proxy.activeCodexSessionCounts().isEmpty)
        try proxy.start(port: 0)
        _ = try await send("race")
        #expect(upstream.capturedRequests.last?.turnState == "")
    }

    @MainActor @Test("Continuous stats writes reach disk before the last request goes quiet")
    func sustainedStatsAndSync() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = UsageStatsStore(fileURL: dir.appendingPathComponent("stats.json"))
        let stats = StatsEngine(store: store, cliReader: .init(sources: []), saveInterval: .milliseconds(150))
        let codex = CodexAuthStore(fileURL: dir.appendingPathComponent("auth.json"), homeDirectory: dir)
        let engine = ProxyEngine(store: .init(fileURL: dir.appendingPathComponent("proxy.json")), codexStore: codex,
                                 codexVaultStore: .init(fileURL: dir.appendingPathComponent("vault.json")),
                                 autoLoad: false, logSink: { _, _ in }, onAccountTokenRefreshed: { _ in })
        try codex.upsertAccount(auth: .init(accessToken: "one", refreshToken: "", accountId: "a"))
        for _ in 0..<14 { engine.scheduleCodexSync() }
        #expect(engine.codexAccounts.isEmpty)
        for _ in 0..<12 {
            stats.record(log: .init(method: "POST", path: "/v1/messages", requestedModel: "astra", resolvedModel: "astra", routeLabel: "Codex (a)", statusCode: 200, durationMs: 1))
            try await Task.sleep(for: .milliseconds(50))
        }
        #expect(store.load().events.count >= 2)
        for _ in 0..<100 where engine.codexAccounts.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        #expect(engine.codexAccounts.map(\.id) == ["a"])
        await stats.flushForTermination()
        #expect(store.load().events.count == 12)
    }

    @MainActor @Test("Stats filters, export, flush, reload and clear see coalesced requests")
    func coalescedStats() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = UsageStatsStore(fileURL: dir.appendingPathComponent("stats.json"))
        let stats = StatsEngine(store: store, cliReader: .init(sources: []))
        func record() {
            stats.record(log: .init(method: "POST", path: "/v1/messages", requestedModel: "astra", resolvedModel: "astra", routeLabel: "Codex (a)", statusCode: 200, durationMs: 42))
        }
        record(); record()
        stats.selectedRange = .day24h
        #expect(stats.snapshot.filteredEventsCount == 2)
        record()
        stats.selectedProvider = "Codex"
        #expect(stats.snapshot.filteredEventsCount == 3)
        record()
        let url = dir.appendingPathComponent("export.json")
        stats.export(to: url, format: .json)
        #expect(UsageStatsStore(fileURL: url).load().events.count == 4)
        record()
        stats.flushNow()
        #expect(stats.snapshot.filteredEventsCount == 5)
        #expect(store.load().events.count == 5)
        record()
        stats.reload()
        #expect(stats.snapshot.filteredEventsCount == 6)
        record()
        stats.clearAll()
        try await Task.sleep(for: .milliseconds(600))
        #expect(stats.events.isEmpty && stats.snapshot.filteredEventsCount == 0)
        #expect(store.load().events.isEmpty)
    }
}

private final class MockCodexCacheProbeServer: @unchecked Sendable {
    typealias Handler = @Sendable (Int32, Int) -> Void
    private let handler: Handler?
    init(handler: Handler? = nil) { self.handler = handler }

    struct Captured: Sendable {
        let body: Data
        let account: String?
        let sessionId: String
        let turnState: String
        let promptCacheKey: String
    }

    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var running = false
    private var _captured: [Captured] = []
    let releaseSlowTurn = DispatchSemaphore(value: 0)

    var capturedRequests: [Captured] {
        lock.withLock { _captured }
    }

    func start() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0, listen(fd, 16) == 0 else {
            Darwin.close(fd)
            throw POSIXError(.EADDRINUSE)
        }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &len)
            }
        }
        let port = UInt16(bigEndian: bound.sin_port)
        lock.withLock {
            listenFD = fd
            running = true
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.acceptLoop(listenFD: fd)
        }
        return port
    }

    func stop() {
        let fd: Int32 = lock.withLock {
            let cur = listenFD
            listenFD = -1
            running = false
            return cur
        }
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }

    private func acceptLoop(listenFD: Int32) {
        while lock.withLock({ running }) {
            var cAddr = sockaddr_in()
            var cLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &cAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.accept(listenFD, sa, &cLen)
                }
            }
            if cfd < 0 { break }
            var noSig: Int32 = 1
            setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &noSig, socklen_t(MemoryLayout<Int32>.size))
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                defer { Darwin.close(cfd) }
                self?.handleClient(cfd)
            }
        }
    }

    private func handleClient(_ fd: Int32) {
        var raw = Data()
        var buf = [UInt8](repeating: 0, count: 16384)
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let delim = Data([0x0D, 0x0A, 0x0D, 0x0A])
        while raw.range(of: delim) == nil {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            raw.append(buf, count: n)
        }
        guard let r = raw.range(of: delim),
              let hdr = String(data: raw[..<r.lowerBound], encoding: .utf8) else { return }
        var cl = 0
        var sessionId = ""
        var turnState = ""
        for line in hdr.components(separatedBy: "\r\n") {
            let lower = line.lowercased()
            if lower.hasPrefix("content-length:") {
                cl = Int(line.dropFirst(15).trimmingCharacters(in: .whitespaces)) ?? 0
            } else if lower.hasPrefix("session_id:") {
                sessionId = String(line.dropFirst(11)).trimmingCharacters(in: .whitespaces)
            } else if lower.hasPrefix("x-codex-turn-state:") {
                turnState = String(line.dropFirst(19)).trimmingCharacters(in: .whitespaces)
            }
        }
        while raw.count - r.upperBound < cl {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            raw.append(buf, count: n)
        }
        let bodyData = Data(raw[r.upperBound..<min(raw.count, r.upperBound + cl)])
        let bodyObj = (try? JSONSerialization.jsonObject(with: bodyData) as? [String: Any]) ?? [:]
        let pck = (bodyObj["prompt_cache_key"] as? String) ?? ""

        let turnIndex: Int = lock.withLock {
            let account = hdr.components(separatedBy: "\r\n").first { $0.lowercased().hasPrefix("chatgpt-account-id:") }
            _captured.append(Captured(body: bodyData, account: account.map { String($0.dropFirst(19)).trimmingCharacters(in: .whitespaces) },
                                      sessionId: sessionId, turnState: turnState, promptCacheKey: pck))
            return _captured.count
        }
        if let handler { return handler(fd, turnIndex) }
        if pck == "race" && turnIndex == 1 { _ = releaseSlowTurn.wait(timeout: .now() + 5) }
        let sse: String
        if pck == "truncated" {
            sse = "data: {\"type\":\"response.created\"}\n\n"
        } else if turnIndex == 1 {
            sse = """
            data: {"type":"response.output_text.delta","delta":"Turn 1 ok"}

            data: {"type":"response.completed","response":{"id":"resp_t1","usage":{"input_tokens":4200,"input_tokens_details":{"cached_tokens":0},"output_tokens":10}}}

            """
        } else {
            sse = """
            data: {"type":"response.output_text.delta","delta":"Turn 2 cached"}

            data: {"type":"response.completed","response":{"id":"resp_t2","usage":{"input_tokens":4500,"input_tokens_details":{"cached_tokens":4096},"output_tokens":12}}}

            """
        }
        let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nx-codex-turn-state: sticky-turn-token-v\(turnIndex)\r\nx-codex-plan-type: plus\r\nContent-Length: \(sse.utf8.count)\r\nConnection: close\r\n\r\n\(sse)"
        _ = resp.withCString { Darwin.send(fd, $0, strlen($0), 0) }
    }
}

/// Minimal local mock ChatGPT Codex Responses server: returns HTTP 429 on `acct-1` and HTTP 200 SSE on `acct-2`.
private final class MockCodexFailoverUpstreamServer: @unchecked Sendable {
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var running = false
    private var _seenAccountIds: [String] = []

    var seenAccountIds: [String] {
        lock.withLock { _seenAccountIds }
    }

    func start() throws -> UInt16 {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw POSIXError(.EIO) }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0, listen(fd, 16) == 0 else {
            Darwin.close(fd)
            throw POSIXError(.EADDRINUSE)
        }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &len)
            }
        }
        let port = UInt16(bigEndian: bound.sin_port)
        lock.withLock {
            listenFD = fd
            running = true
        }
        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.acceptLoop(listenFD: fd)
        }
        return port
    }

    func stop() {
        let fd: Int32 = lock.withLock {
            let cur = listenFD
            listenFD = -1
            running = false
            return cur
        }
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }

    private func acceptLoop(listenFD: Int32) {
        while lock.withLock({ running }) {
            var cAddr = sockaddr_in()
            var cLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &cAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.accept(listenFD, sa, &cLen)
                }
            }
            if cfd < 0 { break }
            var noSig: Int32 = 1
            setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &noSig, socklen_t(MemoryLayout<Int32>.size))
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                defer { Darwin.close(cfd) }
                self?.handleClient(cfd)
            }
        }
    }

    private func handleClient(_ fd: Int32) {
        var raw = Data()
        var buf = [UInt8](repeating: 0, count: 16384)
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let delim = Data([0x0D, 0x0A, 0x0D, 0x0A])
        while raw.range(of: delim) == nil {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            raw.append(buf, count: n)
        }
        if let r = raw.range(of: delim),
           let hdr = String(data: raw[..<r.lowerBound], encoding: .utf8) {
            var cl = 0
            var acctId = ""
            for line in hdr.components(separatedBy: "\r\n") {
                let lower = line.lowercased()
                if lower.hasPrefix("content-length:") {
                    cl = Int(line.dropFirst(15).trimmingCharacters(in: .whitespaces)) ?? 0
                } else if lower.hasPrefix("chatgpt-account-id:") {
                    acctId = String(line.dropFirst(19)).trimmingCharacters(in: .whitespaces)
                }
            }
            while raw.count - r.upperBound < cl {
                let n = Darwin.recv(fd, &buf, buf.count, 0)
                if n <= 0 { break }
                raw.append(buf, count: n)
            }
            lock.withLock { _seenAccountIds.append(acctId) }

            if acctId == "waf" {
                let html = "<html>blocked</html>"
                let resp = "HTTP/1.1 403 Forbidden\r\nContent-Type: text/html\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n\(html)"
                _ = resp.withCString { Darwin.send(fd, $0, strlen($0), 0) }
                return
            }
            if acctId == "acct-1" {
                let errBody = "{\"error\":{\"type\":\"usage_limit_reached\",\"message\":\"You have reached your usage limit\",\"resets_in_seconds\":3600}}"
                let resp = "HTTP/1.1 429 Too Many Requests\r\nContent-Type: application/json\r\nx-codex-primary-used-percent: 100\r\nx-codex-primary-reset-after-seconds: 3600\r\nx-codex-plan-type: plus\r\nContent-Length: \(errBody.utf8.count)\r\nConnection: close\r\n\r\n\(errBody)"
                _ = resp.withCString { Darwin.send(fd, $0, strlen($0), 0) }
                return
            }

            let sse = """
            data: {"type":"response.output_text.delta","delta":"Rotated to account 2!"}

            data: {"type":"response.completed","response":{"id":"resp_ok","status":"completed","usage":{"input_tokens":10,"output_tokens":5}}}

            """
            let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nx-codex-primary-used-percent: 12\r\nx-codex-secondary-used-percent: 5\r\nx-codex-plan-type: plus\r\nContent-Length: \(sse.utf8.count)\r\nConnection: close\r\n\r\n\(sse)"
            _ = resp.withCString { Darwin.send(fd, $0, strlen($0), 0) }
        }
    }
}

private final class LogRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var entries: [ProxyRequestLog] = []

    func append(_ entry: ProxyRequestLog) {
        lock.lock()
        entries.append(entry)
        lock.unlock()
    }

    var last: ProxyRequestLog? {
        lock.lock()
        defer { lock.unlock() }
        return entries.last
    }

    func waitForEntries(_ count: Int) async -> [ProxyRequestLog] {
        for _ in 0..<200 {
            let result = lock.withLock { entries }
            if result.count >= count { return result }
            try? await Task.sleep(for: .milliseconds(5))
        }
        return lock.withLock { entries }
    }

    func contains(where predicate: (ProxyRequestLog) -> Bool) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        return entries.contains(where: predicate)
    }
}

private final class MockOpenAIUpstreamServer: @unchecked Sendable {
    private let lock = NSLock()
    private var listenFD: Int32 = -1
    private var running = false
    private var _slowChunksSent = 0
    private var _agRequests = 0
    var agRequests: Int { lock.withLock { _agRequests } }

    var slowChunksSent: Int {
        lock.lock()
        defer { lock.unlock() }
        return _slowChunksSent
    }

    func start() throws -> UInt16 {
        let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else { throw NSError(domain: "MockUpstream", code: 1) }
        var reuse: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &reuse, socklen_t(MemoryLayout<Int32>.size))
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        addr.sin_addr = in_addr(s_addr: inet_addr("127.0.0.1"))
        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(fd, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0, Darwin.listen(fd, 16) == 0 else {
            Darwin.close(fd)
            throw NSError(domain: "MockUpstream", code: 2)
        }
        var bound = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &bound) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(fd, sa, &len)
            }
        }
        let port = UInt16(bigEndian: bound.sin_port)
        lock.lock()
        listenFD = fd
        running = true
        lock.unlock()

        DispatchQueue.global(qos: .userInitiated).async { [weak self] in
            self?.acceptLoop(listenFD: fd)
        }
        return port
    }

    func stop() {
        lock.lock()
        let fd = listenFD
        listenFD = -1
        running = false
        lock.unlock()
        if fd >= 0 {
            Darwin.shutdown(fd, SHUT_RDWR)
            Darwin.close(fd)
        }
    }

    private func acceptLoop(listenFD: Int32) {
        while true {
            lock.lock()
            let active = running
            lock.unlock()
            if !active { break }
            var cAddr = sockaddr_in()
            var cLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let cfd = withUnsafeMutablePointer(to: &cAddr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.accept(listenFD, sa, &cLen)
                }
            }
            if cfd < 0 { break }
            var noSig: Int32 = 1
            setsockopt(cfd, SOL_SOCKET, SO_NOSIGPIPE, &noSig, socklen_t(MemoryLayout<Int32>.size))
            DispatchQueue.global(qos: .userInitiated).async { [weak self] in
                defer { Darwin.close(cfd) }
                self?.handleClient(cfd)
            }
        }
    }

    private func handleClient(_ fd: Int32) {
        var raw = Data()
        var buf = [UInt8](repeating: 0, count: 16384)
        var tv = timeval(tv_sec: 1, tv_usec: 0)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, socklen_t(MemoryLayout<timeval>.size))
        let delim = Data([0x0D, 0x0A, 0x0D, 0x0A])
        while raw.range(of: delim) == nil {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            raw.append(buf, count: n)
        }
        if let r = raw.range(of: delim),
           let hdr = String(data: raw[..<r.lowerBound], encoding: .utf8) {
            var cl = 0
            for line in hdr.components(separatedBy: "\r\n") {
                if line.lowercased().hasPrefix("content-length:") {
                    cl = Int(line.dropFirst(15).trimmingCharacters(in: .whitespaces)) ?? 0
                }
            }
            while raw.count - r.upperBound < cl {
                let n = Darwin.recv(fd, &buf, buf.count, 0)
                if n <= 0 { break }
                raw.append(buf, count: n)
            }
        }
        guard !raw.isEmpty, let text = String(data: raw, encoding: .utf8) else { return }

        if text.hasPrefix("POST /ag-test ") {
            let count = lock.withLock { _agRequests += 1; return _agRequests }
            let status = count == 1 ? "429 Too Many Requests" : (text.contains("reject") ? "403 Forbidden" : "200 OK")
            let json = #"{"response":{"candidates":[{"content":{"role":"model","parts":[{"text":"OK"}]},"finishReason":"STOP"}]}}"#
            let data = count == 3 ? "data: \(json)\n\n" : json
            let type = count == 3 ? "text/event-stream" : "application/json"
            let resp = "HTTP/1.1 \(status)\r\nContent-Type: \(type)\r\nContent-Length: \(data.utf8.count)\r\nConnection: close\r\n\r\n\(data)"
            _ = resp.withCString { Darwin.send(fd, $0, strlen($0), 0) }
            return
        }

        if text.hasPrefix("GET /v1/models") {
            let body = "{\"object\":\"list\",\"data\":[{\"id\":\"mock-fast\"},{\"id\":\"mock-slow\"}]}"
            let resp = "HTTP/1.1 200 OK\r\nContent-Type: application/json\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            _ = resp.withCString { Darwin.send(fd, $0, strlen($0), 0) }
            return
        }

        if text.contains("\"mock-drop\"") {
            let chunk = "data: {\"id\":\"d1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"partial\"},\"finish_reason\":null}]}\n\n"
            let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: 50000\r\nConnection: close\r\n\r\n\(chunk)"
            _ = resp.withCString { Darwin.send(fd, $0, strlen($0), 0) }
            usleep(40_000)
            // Send TCP RST to force immediate mid-stream error in URLSession
            var lin = linger(l_onoff: 1, l_linger: 0)
            setsockopt(fd, SOL_SOCKET, SO_LINGER, &lin, socklen_t(MemoryLayout<linger>.size))
            return
        }

        if text.contains("\"mock-slow\"") {
            let hdr = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nConnection: close\r\n\r\n"
            _ = hdr.withCString { Darwin.send(fd, $0, strlen($0), 0) }
            for i in 0..<100 {
                let ev = "data: {\"id\":\"s1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{\"content\":\"tok\(i) \"},\"finish_reason\":null}]}\n\n"
                let sent = ev.withCString { Darwin.send(fd, $0, strlen($0), 0) }
                if sent <= 0 { break }
                lock.lock()
                _slowChunksSent += 1
                lock.unlock()
                usleep(40_000)
            }
            return
        }

        if text.contains("\"mock-cached\"") {
            let includeUsage = text.contains("\"include_usage\":true") || text.contains("\"include_usage\": true")
            let usageChunk = includeUsage
                ? "data: {\"id\":\"c1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}],\"usage\":{\"prompt_tokens\":1000,\"completion_tokens\":80,\"prompt_tokens_details\":{\"cached_tokens\":750},\"completion_tokens_details\":{\"reasoning_tokens\":42}}}\n\n"
                : "data: {\"id\":\"c1\",\"object\":\"chat.completion.chunk\",\"choices\":[{\"index\":0,\"delta\":{},\"finish_reason\":\"stop\"}]}\n\n"
            let sse = """
            data: {"id":"c1","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":"Cached reply"},"finish_reason":null}]}

            \(usageChunk)data: [DONE]

            """
            let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: \(sse.utf8.count)\r\nConnection: close\r\n\r\n\(sse)"
            _ = resp.withCString { Darwin.send(fd, $0, strlen($0), 0) }
            return
        }

        let sse = """
        data: {"id":"f1","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":"Hello from mock"},"finish_reason":null}]}

        data: {"id":"f1","object":"chat.completion.chunk","choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":120,"completion_tokens":45}}

        data: [DONE]

        """
        let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: \(sse.utf8.count)\r\nConnection: close\r\n\r\n\(sse)"
        _ = resp.withCString { Darwin.send(fd, $0, strlen($0), 0) }
    }
}
