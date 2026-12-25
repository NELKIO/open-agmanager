import Foundation
import Network

public enum OAuthLoopbackError: LocalizedError, Sendable {
    case bindFailed(String)
    case cancelled
    case timedOut
    case stateMismatch
    case oauthError(String)

    public var errorDescription: String? {
        switch self {
        case .bindFailed(let m): return "Could not start local callback server: \(m)"
        case .cancelled: return "Sign-in cancelled"
        case .timedOut: return "Sign-in timed out"
        case .stateMismatch: return "OAuth state mismatch"
        case .oauthError(let e): return "OAuth error: \(e)"
        }
    }
}

/// Non-blocking loopback HTTP server for desktop OAuth sign-in (Google on ephemeral `127.0.0.1:0/oauth-callback`
/// or ChatGPT/Codex PKCE on `localhost:1455/auth/callback`).
/// Safely ignores speculative browser preconnects and `/favicon.ico` requests until the configured callback path arrives.
public final class OAuthLoopbackServer: @unchecked Sendable {
    private let lock = NSLock()
    private let queue = DispatchQueue(label: "com.nelkio.openagmanager.oauth", qos: .userInitiated)
    private let queueKey = DispatchSpecificKey<Void>()
    private var listenerClosures: DispatchGroup?
    private var listener: NWListener?
    private var ipv6Listener: NWListener?
    private var continuation: CheckedContinuation<String, Error>?
    private var timeoutWorkItem: DispatchWorkItem?
    private var stopped = false
    private var pendingResult: Result<String, OAuthLoopbackError>?

    public private(set) var port: UInt16 = 0
    public let requestedPort: UInt16
    public let callbackPath: String
    public let redirectHost: String
    public let state: String = UUID().uuidString.replacingOccurrences(of: "-", with: "")

    public var redirectURI: String {
        "http://\(redirectHost):\(port)\(callbackPath)"
    }

    public init(
        port: UInt16 = 0,
        callbackPath: String = "/oauth-callback",
        redirectHost: String = "127.0.0.1"
    ) {
        self.requestedPort = port
        self.callbackPath = callbackPath.hasPrefix("/") ? callbackPath : "/\(callbackPath)"
        self.redirectHost = redirectHost
        queue.setSpecific(key: queueKey, value: ())
    }

    deinit {
        stop()
    }

    public func start() throws {
        lock.lock()
        if listener != nil {
            lock.unlock()
            return
        }
        stopped = false
        pendingResult = nil
        lock.unlock()

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = (requestedPort == 0)
        let nwPort: NWEndpoint.Port = requestedPort > 0
            ? (NWEndpoint.Port(rawValue: requestedPort) ?? .any)
            : .any
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)

        let newListener: NWListener
        do {
            newListener = try NWListener(using: params)
        } catch {
            throw OAuthLoopbackError.bindFailed(error.localizedDescription)
        }

        final class StartBox: @unchecked Sendable {
            let lock = NSLock()
            var done = false
            var port: UInt16 = 0
            var error: String?
        }

        let sem = DispatchSemaphore(value: 0)
        let box = StartBox()
        let closures = DispatchGroup()
        closures.enter()

        newListener.stateUpdateHandler = { [weak self, weak newListener] state in
            switch state {
            case .ready:
                let p = newListener?.port?.rawValue ?? 0
                box.lock.lock()
                if !box.done {
                    box.done = true
                    box.port = p
                    box.lock.unlock()
                    sem.signal()
                } else {
                    box.lock.unlock()
                }
            case .failed(let err):
                box.lock.lock()
                if !box.done {
                    box.done = true
                    box.error = err.localizedDescription
                    box.lock.unlock()
                    sem.signal()
                } else {
                    box.lock.unlock()
                    self?.complete(with: .failure(.cancelled))
                }
            case .cancelled:
                closures.leave()
                box.lock.lock()
                if !box.done {
                    box.done = true
                    box.error = "Listener cancelled"
                    box.lock.unlock()
                    sem.signal()
                } else {
                    box.lock.unlock()
                }
            default:
                break
            }
        }

        newListener.newConnectionHandler = { [weak self] conn in
            self?.handleConnection(conn)
        }

        newListener.start(queue: queue)

        if sem.wait(timeout: .now() + 5) == .timedOut {
            newListener.cancel()
            throw OAuthLoopbackError.bindFailed("Timed out waiting for listener")
        }

        box.lock.lock()
        let errMsg = box.error
        let boundPort = box.port
        box.lock.unlock()

        if let errMsg {
            newListener.cancel()
            throw OAuthLoopbackError.bindFailed(errMsg)
        }

        // Best-effort IPv6 loopback listener (`[::1]:port`) when using `localhost` so browsers resolving `::1` first connect immediately.
        var v6: NWListener? = nil
        if redirectHost.lowercased() == "localhost", let v6Port = NWEndpoint.Port(rawValue: boundPort) {
            let v6Params = NWParameters.tcp
            v6Params.allowLocalEndpointReuse = (requestedPort == 0)
            v6Params.requiredLocalEndpoint = .hostPort(host: .ipv6(.loopback), port: v6Port)
            if let l6 = try? NWListener(using: v6Params) {
                closures.enter()
                l6.stateUpdateHandler = { state in
                    if case .cancelled = state { closures.leave() }
                }
                l6.newConnectionHandler = { [weak self] conn in
                    self?.handleConnection(conn)
                }
                l6.start(queue: queue)
                v6 = l6
            }
        }

        lock.lock()
        if stopped {
            lock.unlock()
            newListener.cancel()
            v6?.cancel()
            throw OAuthLoopbackError.cancelled
        }
        self.listenerClosures = closures
        self.listener = newListener
        self.ipv6Listener = v6
        self.port = boundPort
        lock.unlock()
    }

    public func stop() {
        complete(with: .failure(.cancelled), waitForClose: true)
    }

    public func waitForCode(timeoutSeconds: Int = 180) async throws -> String {
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { cont in
                lock.lock()
                if let result = pendingResult {
                    pendingResult = nil
                    lock.unlock()
                    switch result {
                    case .success(let code): cont.resume(returning: code)
                    case .failure(let err): cont.resume(throwing: err)
                    }
                    return
                }
                if stopped || listener == nil || continuation != nil {
                    lock.unlock()
                    cont.resume(throwing: OAuthLoopbackError.cancelled)
                    return
                }
                continuation = cont
                let item = DispatchWorkItem { [weak self] in
                    self?.complete(with: .failure(.timedOut))
                }
                timeoutWorkItem = item
                queue.asyncAfter(deadline: .now() + .seconds(max(1, timeoutSeconds)), execute: item)
                lock.unlock()
            }
        } onCancel: {
            self.stop()
        }
    }

    private func complete(with result: Result<String, OAuthLoopbackError>, waitForClose: Bool = false) {
        lock.lock()
        let closures = listenerClosures
        let cont = continuation
        continuation = nil
        timeoutWorkItem?.cancel()
        timeoutWorkItem = nil
        let activeListener = listener
        listener = nil
        let activeV6 = ipv6Listener
        ipv6Listener = nil
        if cont == nil && !stopped {
            pendingResult = result
        }
        stopped = true
        lock.unlock()

        activeListener?.cancel()
        activeV6?.cancel()
        // Wait for both sockets before resuming the sign-in task, but never block
        // the serial queue that delivers the cancellation callbacks.
        if waitForClose, DispatchQueue.getSpecific(key: queueKey) == nil {
            _ = closures?.wait(timeout: .now() + 1.5)
        }

        if let cont {
            switch result {
            case .success(let code): cont.resume(returning: code)
            case .failure(let err): cont.resume(throwing: err)
            }
        }
    }

    private final class ConnectionReader: @unchecked Sendable {
        private let conn: NWConnection
        private let queue: DispatchQueue
        private weak var server: OAuthLoopbackServer?
        private var received = Data()
        private let readTimeout: DispatchWorkItem

        init(conn: NWConnection, queue: DispatchQueue, server: OAuthLoopbackServer) {
            self.conn = conn
            self.queue = queue
            self.server = server
            self.readTimeout = DispatchWorkItem { [weak conn] in
                conn?.cancel()
            }
        }

        func start() {
            conn.start(queue: queue)
            queue.asyncAfter(deadline: .now() + 10, execute: readTimeout)
            readNext()
        }

        private func readNext() {
            conn.receive(minimumIncompleteLength: 1, maximumLength: 16384) { data, _, isComplete, error in
                guard let server = self.server else {
                    self.readTimeout.cancel()
                    self.conn.cancel()
                    return
                }
                if let data, !data.isEmpty {
                    self.received.append(data)
                }
                let hasFirstLine = self.received.range(of: Data([0x0D, 0x0A])) != nil
                let hasHeaders = self.received.range(of: Data([0x0D, 0x0A, 0x0D, 0x0A])) != nil
                if hasHeaders || hasFirstLine || isComplete || error != nil || self.received.count >= 16384 {
                    self.readTimeout.cancel()
                    guard !self.received.isEmpty,
                          let requestText = String(data: self.received, encoding: .utf8)
                              ?? String(data: self.received, encoding: .isoLatin1) else {
                        // Ignore speculative empty preconnects without aborting sign-in
                        self.conn.cancel()
                        return
                    }
                    server.processRequest(requestText, on: self.conn)
                } else {
                    self.readNext()
                }
            }
        }
    }

    private func handleConnection(_ conn: NWConnection) {
        let reader = ConnectionReader(conn: conn, queue: queue, server: self)
        reader.start()
    }

    private func processRequest(_ requestText: String, on conn: NWConnection) {
        lock.lock()
        let alreadyStopped = stopped
        lock.unlock()
        if alreadyStopped {
            let body = "Sign-in session expired or cancelled"
            let resp = "HTTP/1.1 410 Gone\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            conn.send(content: Data(resp.utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                conn.cancel()
            })
            return
        }

        let firstLine = requestText.components(separatedBy: "\r\n").first ?? ""
        let parts = firstLine.split(separator: " ")
        let rawPath = parts.count >= 2 ? String(parts[1]) : ""
        let cleanPath = rawPath.components(separatedBy: "?").first ?? rawPath

        // Ignore browser auxiliary requests like /favicon.ico without terminating the OAuth flow
        if cleanPath != callbackPath {
            let body = "Not Found"
            let resp = "HTTP/1.1 404 Not Found\r\nContent-Type: text/plain; charset=utf-8\r\nContent-Length: \(body.utf8.count)\r\nConnection: close\r\n\r\n\(body)"
            conn.send(content: Data(resp.utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                conn.cancel()
            })
            return
        }

        let parsed = Self.parseCallbackRequest(requestText, expectedState: state)
        let statusLine: String
        let html: String
        switch parsed {
        case .success:
            statusLine = "HTTP/1.1 200 OK"
            html = """
            <!doctype html><html><head><meta charset="utf-8"><title>Open AGManager</title>
            <style>body{font-family:-apple-system,system-ui,sans-serif;background:#111;color:#eee;display:flex;align-items:center;justify-content:center;height:100vh;margin:0}
            .card{background:#1c1c1e;border:1px solid #333;border-radius:14px;padding:28px 36px;text-align:center}
            h2{margin:0 0 8px;color:#34c759}p{margin:0;color:#aaa;font-size:14px}</style></head>
            <body><div class="card"><h2>Signed in</h2><p>Account received by Open AGManager. You can close this tab.</p></div></body></html>
            """
        case .failure(let err):
            statusLine = "HTTP/1.1 400 Bad Request"
            let safeMsg = Self.htmlEscape(err.localizedDescription)
            html = """
            <!doctype html><html><head><meta charset="utf-8"><title>Open AGManager</title></head>
            <body style="font-family:-apple-system,sans-serif;padding:32px"><h3>Sign-in failed</h3><p>\(safeMsg)</p></body></html>
            """
        }

        let response = "\(statusLine)\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n\(html)"
        conn.send(content: Data(response.utf8), contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { [weak self] _ in
            conn.cancel()
            if case .failure(.stateMismatch) = parsed { return }
            self?.complete(with: parsed)
        })
    }

    public static func htmlEscape(_ text: String) -> String {
        text
            .replacingOccurrences(of: "&", with: "&amp;")
            .replacingOccurrences(of: "<", with: "&lt;")
            .replacingOccurrences(of: ">", with: "&gt;")
            .replacingOccurrences(of: "\"", with: "&quot;")
            .replacingOccurrences(of: "'", with: "&#39;")
    }

    public static func parseCallbackRequest(_ requestText: String, expectedState: String) -> Result<String, OAuthLoopbackError> {
        guard let firstLine = requestText.components(separatedBy: "\r\n").first else {
            return .failure(.oauthError("Empty HTTP request"))
        }
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2,
              let comps = URLComponents(string: "http://127.0.0.1" + parts[1]) else {
            return .failure(.stateMismatch)
        }
        let items = comps.queryItems ?? []
        let states = items.filter { $0.name == "state" }
        guard parts.first == "GET", states.count == 1, states.first?.value == expectedState else {
            return .failure(.stateMismatch)
        }
        if let err = items.first(where: { $0.name == "error" })?.value {
            return .failure(.oauthError(err))
        }
        guard let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty else {
            return .failure(.oauthError("Missing authorization code"))
        }
        return .success(code)
    }
}
