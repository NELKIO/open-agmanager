import Foundation
import Darwin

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
        case .oauthError(let e): return "Google OAuth error: \(e)"
        }
    }
}

/// Ephemeral loopback HTTP server on `127.0.0.1:0` for Google OAuth desktop sign-in.
public final class OAuthLoopbackServer: @unchecked Sendable {
    private var serverFD: Int32 = -1
    public private(set) var port: UInt16 = 0
    public let state: String = UUID().uuidString.replacingOccurrences(of: "-", with: "")

    public var redirectURI: String {
        "http://127.0.0.1:\(port)/oauth-callback"
    }

    public init() {}

    deinit {
        stop()
    }

    public func start() throws {
        let fd = socket(AF_INET, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw OAuthLoopbackError.bindFailed("socket() failed")
        }
        var yes: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_REUSEADDR, &yes, socklen_t(MemoryLayout<Int32>.size))

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0 // ephemeral port
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")

        let bindRes = withUnsafePointer(to: &addr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                Darwin.bind(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        guard bindRes == 0 else {
            close(fd)
            throw OAuthLoopbackError.bindFailed("bind() failed")
        }

        var boundAddr = sockaddr_in()
        var len = socklen_t(MemoryLayout<sockaddr_in>.size)
        let nameRes = withUnsafeMutablePointer(to: &boundAddr) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                getsockname(fd, $0, &len)
            }
        }
        guard nameRes == 0 else {
            close(fd)
            throw OAuthLoopbackError.bindFailed("getsockname() failed")
        }
        self.port = UInt16(bigEndian: boundAddr.sin_port)

        guard listen(fd, 4) == 0 else {
            close(fd)
            throw OAuthLoopbackError.bindFailed("listen() failed")
        }
        self.serverFD = fd
    }

    public func stop() {
        if serverFD >= 0 {
            let fd = serverFD
            serverFD = -1
            shutdown(fd, SHUT_RDWR)
            close(fd)
        }
    }

    public func waitForCode(timeoutSeconds: Int = 180) async throws -> String {
        let fd = serverFD
        let expectedState = state
        return try await withCheckedThrowingContinuation { cont in
            DispatchQueue.global(qos: .userInitiated).async {
                var pfd = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
                let ready = poll(&pfd, 1, Int32(timeoutSeconds * 1000))
                if ready == 0 {
                    cont.resume(throwing: OAuthLoopbackError.timedOut)
                    return
                }
                if ready < 0 || (pfd.revents & Int16(POLLNVAL | POLLERR | POLLHUP)) != 0 {
                    cont.resume(throwing: OAuthLoopbackError.cancelled)
                    return
                }

                let clientFD = accept(fd, nil, nil)
                guard clientFD >= 0 else {
                    cont.resume(throwing: OAuthLoopbackError.cancelled)
                    return
                }
                defer { close(clientFD) }

                var buf = [UInt8](repeating: 0, count: 8192)
                let n = read(clientFD, &buf, buf.count)
                let requestText = n > 0 ? (String(bytes: buf[0..<n], encoding: .utf8) ?? "") : ""

                let parsed = Self.parseCallbackRequest(requestText, expectedState: expectedState)
                let html: String
                switch parsed {
                case .success:
                    html = """
                    <!doctype html><html><head><meta charset="utf-8"><title>Open AG Patcher</title>
                    <style>body{font-family:-apple-system,system-ui,sans-serif;background:#111;color:#eee;display:flex;align-items:center;justify-content:center;height:100vh;margin:0}
                    .card{background:#1c1c1e;border:1px solid #333;border-radius:14px;padding:28px 36px;text-align:center}
                    h2{margin:0 0 8px;color:#34c759}p{margin:0;color:#aaa;font-size:14px}</style></head>
                    <body><div class="card"><h2>Signed in</h2><p>Account received by Open AG Patcher. You can close this tab.</p></div></body></html>
                    """
                case .failure(let err):
                    html = """
                    <!doctype html><html><head><meta charset="utf-8"><title>Open AG Patcher</title></head>
                    <body style="font-family:-apple-system,sans-serif;padding:32px"><h3>Sign-in failed</h3><p>\(err.localizedDescription)</p></body></html>
                    """
                }

                let response = "HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\nContent-Length: \(html.utf8.count)\r\nConnection: close\r\n\r\n\(html)"
                _ = response.withCString { ptr in
                    write(clientFD, ptr, strlen(ptr))
                }

                switch parsed {
                case .success(let code): cont.resume(returning: code)
                case .failure(let err): cont.resume(throwing: err)
                }
            }
        }
    }

    public static func parseCallbackRequest(_ requestText: String, expectedState: String) -> Result<String, OAuthLoopbackError> {
        guard let firstLine = requestText.components(separatedBy: "\r\n").first else {
            return .failure(.oauthError("Empty HTTP request"))
        }
        let parts = firstLine.split(separator: " ")
        guard parts.count >= 2,
              let comps = URLComponents(string: "http://127.0.0.1" + parts[1]) else {
            return .failure(.oauthError("Malformed callback URL"))
        }
        let items = comps.queryItems ?? []
        if let err = items.first(where: { $0.name == "error" })?.value {
            return .failure(.oauthError(err))
        }
        let returnedState = items.first(where: { $0.name == "state" })?.value ?? ""
        guard returnedState == expectedState else {
            return .failure(.stateMismatch)
        }
        guard let code = items.first(where: { $0.name == "code" })?.value, !code.isEmpty else {
            return .failure(.oauthError("Missing authorization code"))
        }
        return .success(code)
    }
}
