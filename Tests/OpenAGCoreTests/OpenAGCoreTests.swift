import Testing
import Foundation
import Darwin
@testable import OpenAGCore

@Suite("OpenAGCore Regression & Proxy Tests")
struct OpenAGCoreTests {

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
        let server = LocalProxyServer(config: ProxyConfig(port: 0, apiKey: "test-secret", requireAuth: true))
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
        #expect(!truncStr.contains("200 OK"))

        // 4. Malformed / truncated chunked body must be rejected
        let badChunked = "POST /v1/messages/count_tokens HTTP/1.1\r\nHost: 127.0.0.1\r\nx-api-key: test-secret\r\nTransfer-Encoding: chunked\r\n\r\n20\r\nshort"
        let badResp = sendRawTCP(port: port, payload: Data(badChunked.utf8), halfCloseWrite: true)
        let badStr = String(data: badResp, encoding: .utf8) ?? ""
        #expect(!badStr.contains("200 OK"))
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
        let proxy = LocalProxyServer(config: cfg)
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
        payload.withUnsafeBytes { raw in
            if let base = raw.baseAddress {
                _ = Darwin.send(fd, base, payload.count, 0)
            }
        }
        if halfCloseWrite {
            Darwin.shutdown(fd, SHUT_WR)
        }
        var out = Data()
        var buf = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.recv(fd, &buf, buf.count, 0)
            if n <= 0 { break }
            out.append(buf, count: n)
        }
        return out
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

        let sse = """
        data: {"id":"f1","object":"chat.completion.chunk","choices":[{"index":0,"delta":{"content":"Hello from mock"},"finish_reason":null}]}

        data: {"id":"f1","object":"chat.completion.chunk","choices":[{"index":0,"delta":{},"finish_reason":"stop"}],"usage":{"prompt_tokens":120,"completion_tokens":45}}

        data: [DONE]

        """
        let resp = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream\r\nContent-Length: \(sse.utf8.count)\r\nConnection: close\r\n\r\n\(sse)"
        _ = resp.withCString { Darwin.send(fd, $0, strlen($0), 0) }
    }
}
