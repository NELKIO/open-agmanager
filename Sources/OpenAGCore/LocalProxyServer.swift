import Foundation
import Network

public enum LocalProxyError: LocalizedError, Sendable {
    case bindFailed(port: Int, reason: String)
    case alreadyRunning

    public var errorDescription: String? {
        switch self {
        case .bindFailed(let port, let reason):
            return "Failed to bind 127.0.0.1:\(port) (\(reason))"
        case .alreadyRunning:
            return "Proxy server is already running"
        }
    }
}

// MARK: - Non-blocking Client Connection (Network.framework)

private final class AsyncClientConnection: @unchecked Sendable {
    private let connection: NWConnection
    private let queue: DispatchQueue
    private let stateLock = NSLock()
    private var _isClosed = false
    private var _didFinish = false
    private var receivedFIN = false
    private var cancelRequest: (@Sendable () -> Void)?
    private weak var upstream: UpstreamStreamDelegate?
    private enum Delivery { case awaitingHeaders, sse, other }
    private var delivery = Delivery.awaitingHeaders

    init(connection: NWConnection, queue: DispatchQueue) {
        self.connection = connection
        self.queue = queue
        self.connection.stateUpdateHandler = { [weak self] state in
            switch state {
            case .failed, .cancelled:
                self?.markClosed()
            default:
                break
            }
        }
        self.connection.start(queue: queue)
    }

    var isClosed: Bool {
        stateLock.lock()
        defer { stateLock.unlock() }
        return _isClosed
    }

    private func markClosed() {
        stateLock.lock()
        _isClosed = true
        let cancel = cancelRequest
        let active = upstream
        cancelRequest = nil
        upstream = nil
        stateLock.unlock()
        cancel?()
        active?.cancel()
    }

    func onClose(_ cancel: @escaping @Sendable () -> Void) {
        let closed = stateLock.withLock {
            if !_isClosed { cancelRequest = cancel }
            return _isClosed
        }
        if closed { cancel() }
    }

    func observeUpstream(_ delegate: UpstreamStreamDelegate) {
        let closed = stateLock.withLock {
            upstream = delegate
            return _isClosed
        }
        if closed { delegate.cancel() }
    }

    // Only one HTTP request per connection. A read-side FIN is ambiguous:
    // shutdown(SHUT_WR) is valid. Confirm a lost reader via harmless interim
    // responses / SSE comments, never by rejecting the FIN itself.
    func observePeer() {
        guard !isClosed else { return }
        // Network.framework can deliver the final request bytes and FIN together.
        // A second receive after EOF can report ENOTCONN even with a live reader.
        if stateLock.withLock({ receivedFIN }) { scheduleProbe(); return }
        connection.receive(minimumIncompleteLength: 1, maximumLength: 4096) { [weak self] _, _, eof, error in
            guard let self, !self.isClosed else { return }
            if error != nil { self.markClosed() }
            else if eof { self.scheduleProbe() }
            else { self.observePeer() }
        }
    }

    private func scheduleProbe() {
        queue.asyncAfter(deadline: .now() + 0.5) { [weak self] in
            guard let self else { return }
            self.stateLock.withLock {
                guard !self._isClosed else { return }
                let probe: String
                switch self.delivery {
                case .awaitingHeaders: probe = "HTTP/1.1 102 Processing\r\n\r\n"
                case .sse: probe = "3\r\n:\n\n\r\n"
                case .other: return
                }
                self.connection.send(content: Data(probe.utf8), completion: .contentProcessed { [weak self] error in
                    if error != nil { self?.markClosed() } else { self?.scheduleProbe() }
                })
            }
        }
    }

    func readChunk(maxLength: Int = 65536, timeoutSeconds: TimeInterval = 30) async -> Data? {
        if stateLock.withLock({ _isClosed || receivedFIN }) { return nil }
        return await withCheckedContinuation { cont in
            final class ResumeGate: @unchecked Sendable {
                private let lock = NSLock()
                private var resumed = false
                private var timeoutItem: DispatchWorkItem?

                func setTimeout(_ item: DispatchWorkItem) {
                    lock.lock()
                    if resumed {
                        lock.unlock()
                        item.cancel()
                        return
                    }
                    timeoutItem = item
                    lock.unlock()
                }

                func tryResume(_ cont: CheckedContinuation<Data?, Never>, with value: Data?) -> Bool {
                    lock.lock()
                    guard !resumed else {
                        lock.unlock()
                        return false
                    }
                    resumed = true
                    let item = timeoutItem
                    timeoutItem = nil
                    lock.unlock()
                    item?.cancel()
                    cont.resume(returning: value)
                    return true
                }
            }

            let gate = ResumeGate()
            let timeoutItem = DispatchWorkItem { [weak self] in
                if gate.tryResume(cont, with: nil) {
                    self?.close()
                }
            }
            gate.setTimeout(timeoutItem)
            queue.asyncAfter(deadline: .now() + timeoutSeconds, execute: timeoutItem)

            connection.receive(minimumIncompleteLength: 1, maximumLength: maxLength) { [weak self] content, _, isComplete, error in
                if let error {
                    _ = error
                    self?.markClosed()
                    _ = gate.tryResume(cont, with: nil)
                    return
                }
                if isComplete, let self { self.stateLock.withLock { self.receivedFIN = true } }
                _ = gate.tryResume(cont, with: content?.isEmpty == false ? content : nil)
            }
        }
    }

    @discardableResult
    func sendAll(_ data: Data, startsSSE: Bool = false, finishes: Bool = false, interim: Bool = false,
                 atEventBoundary: Bool? = nil) async -> Bool {
        guard !data.isEmpty else { return !isClosed }
        if isClosed { return false }
        return await withCheckedContinuation { cont in
            stateLock.lock()
            defer { stateLock.unlock() }
            if let atEventBoundary { delivery = atEventBoundary ? .sse : .other }
            else if startsSSE { delivery = .sse }
            else if !interim && (delivery == .awaitingHeaders || finishes) { delivery = .other }
            connection.send(content: data, completion: .contentProcessed { [weak self] error in
                if error != nil {
                    self?.markClosed()
                    cont.resume(returning: false)
                } else {
                    cont.resume(returning: self?.isClosed == false)
                }
            })
        }
    }

    func finishAndClose() async {
        let state: (didFinish: Bool, alreadyClosed: Bool) = stateLock.withLock {
            if _didFinish {
                return (true, true)
            }
            let closed = _isClosed
            _didFinish = true
            _isClosed = true
            cancelRequest = nil
            upstream = nil
            return (false, closed)
        }
        if state.didFinish { return }

        if state.alreadyClosed {
            connection.cancel()
            return
        }
        await withCheckedContinuation { (cont: CheckedContinuation<Void, Never>) in
            connection.send(content: nil, contentContext: .finalMessage, isComplete: true, completion: .contentProcessed { _ in
                cont.resume()
            })
        }
        // Delay hard cancel slightly after TCP FIN so clients (Bun/Node) finish draining buffered chunks without receiving TCP RST.
        let conn = connection
        queue.asyncAfter(deadline: .now() + 1.5) {
            conn.cancel()
        }
    }

    func close() {
        markClosed()
        connection.cancel()
    }
}

// MARK: - Buffered Upstream Chunk Stream (with immediate task.cancel() on termination)

private final class UpstreamStreamDelegate: NSObject, URLSessionDataDelegate, @unchecked Sendable {
    private let lock = NSCondition()
    private var responseContinuation: CheckedContinuation<(Int, [String: String], AsyncThrowingStream<Data, Error>), Error>?
    private var chunkContinuation: AsyncThrowingStream<Data, Error>.Continuation?
    private var hasResponded = false
    private var isCancelled = false
    private weak var task: URLSessionDataTask?
    private var bufferedBytes = 0
    private var suspended = false
    private let highWater = 2 * 1024 * 1024
    private let lowWater = 512 * 1024

    func consumed(_ count: Int) {
        lock.withLock {
            bufferedBytes -= count
            if suspended && bufferedBytes <= lowWater && !isCancelled {
                suspended = false
                lock.broadcast()
                task?.resume()
            }
        }
    }

    func attach(
        task: URLSessionDataTask,
        responseContinuation: CheckedContinuation<(Int, [String: String], AsyncThrowingStream<Data, Error>), Error>
    ) {
        lock.lock()
        if isCancelled || hasResponded {
            lock.unlock()
            task.cancel()
            responseContinuation.resume(throwing: CancellationError())
            return
        }
        self.task = task
        self.responseContinuation = responseContinuation
        lock.unlock()
    }

    func cancel() {
        lock.lock()
        isCancelled = true
        lock.broadcast()
        let respCont = responseContinuation
        responseContinuation = nil
        let chunkCont = chunkContinuation
        chunkContinuation = nil
        hasResponded = true
        let t = task
        lock.unlock()

        t?.cancel()
        respCont?.resume(throwing: CancellationError())
        chunkCont?.finish()
    }

    func urlSession(
        _ session: URLSession,
        dataTask: URLSessionDataTask,
        didReceive response: URLResponse,
        completionHandler: @escaping (URLSession.ResponseDisposition) -> Void
    ) {
        let httpResp = response as? HTTPURLResponse
        let status = httpResp?.statusCode ?? 502
        var headers: [String: String] = [:]
        if let rawHeaders = httpResp?.allHeaderFields {
            for (k, v) in rawHeaders {
                headers[String(describing: k).lowercased()] = String(describing: v)
            }
        }
        var streamCont: AsyncThrowingStream<Data, Error>.Continuation?
        let stream = AsyncThrowingStream<Data, Error> { cont in
            streamCont = cont
            cont.onTermination = { [weak dataTask] _ in
                dataTask?.cancel()
            }
        }

        lock.lock()
        if isCancelled || hasResponded {
            lock.unlock()
            streamCont?.finish()
            completionHandler(.cancel)
            return
        }
        self.chunkContinuation = streamCont
        let respCont = self.responseContinuation
        self.responseContinuation = nil
        self.hasResponded = true
        lock.unlock()

        respCont?.resume(returning: (status, headers, stream))
        completionHandler(.allow)
    }

    func urlSession(_ session: URLSession, dataTask: URLSessionDataTask, didReceive data: Data) {
        guard !data.isEmpty else { return }
        lock.lock()
        // Already scheduled URLSession callbacks may arrive after suspend().
        // Gate those too, so overshoot is limited to one callback, not the
        // entire queue. Only the dedicated serial delegate queue can wait.
        while suspended && !isCancelled { lock.wait() }
        guard let cont = chunkContinuation, !isCancelled else { lock.unlock(); return }
        bufferedBytes += data.count
        if !suspended && bufferedBytes >= highWater {
            suspended = true
            dataTask.suspend()
        }
        lock.unlock()
        cont.yield(data)
    }

    func urlSession(_ session: URLSession, task: URLSessionTask, didCompleteWithError error: Error?) {
        lock.lock()
        let respCont = responseContinuation
        responseContinuation = nil
        let chunkCont = chunkContinuation
        chunkContinuation = nil
        let alreadyResponded = hasResponded
        hasResponded = true
        lock.unlock()

        if !alreadyResponded {
            let err = error ?? URLError(.badServerResponse)
            respCont?.resume(throwing: err)
        } else if let error {
            chunkCont?.finish(throwing: error)
        } else {
            chunkCont?.finish()
        }
        session.finishTasksAndInvalidate()
    }

    func urlSession(_ session: URLSession, didBecomeInvalidWithError error: Error?) {
        lock.lock()
        let respCont = responseContinuation
        responseContinuation = nil
        let chunkCont = chunkContinuation
        chunkContinuation = nil
        let alreadyResponded = hasResponded
        hasResponded = true
        lock.unlock()

        if !alreadyResponded {
            respCont?.resume(throwing: error ?? CancellationError())
        } else if let error {
            chunkCont?.finish(throwing: error)
        } else {
            chunkCont?.finish()
        }
    }
}

// MARK: - Session-Affine Load Balancer

/// Balances distinct concurrent conversations/subagents across healthy accounts in the same tier
/// while pinning every conversation's `sessionKey` to its assigned account so KV/prompt caches stay hot.
public final class SessionAccountBalancer: @unchecked Sendable {
    public struct Candidate: Sendable {
        public let id: String
        /// Tier priority band (higher wins; e.g. PRO > PLUS > FREE, or paid PRO > Trial > Free).
        public let tierBand: Int
        /// Effective remaining quota percentage (0...100).
        public let remainingPercent: Int
        /// Whether this account is healthy and eligible (not exhausted/cooldown/revoked).
        public let isHealthy: Bool
        /// Whether this account is the user's preferred active account (tie-breaker on an idle pool).
        public let isPreferred: Bool
        /// Deterministic tie-breaker key (e.g. lowercased email/id).
        public let sortKey: String

        public init(
            id: String,
            tierBand: Int,
            remainingPercent: Int,
            isHealthy: Bool,
            isPreferred: Bool,
            sortKey: String
        ) {
            self.id = id
            self.tierBand = tierBand
            self.remainingPercent = remainingPercent
            self.isHealthy = isHealthy
            self.isPreferred = isPreferred
            self.sortKey = sortKey
        }
    }

    private struct PinEntry {
        var accountId: String
        var lastSeenAt: TimeInterval
        var confirmed: Bool
        let generation = UUID()
        var holders = 0
        var lastSuccess: UInt64 = 0
    }

    struct Attempt: Sendable {
        let sessionKey: String
        let accountId: String
        let generation: UUID
        let sequence: UInt64
    }

    private var sequence: UInt64 = 0
    private let lock = NSLock()
    private var pins: [String: PinEntry] = [:]
    private var inFlight: [String: Int] = [:]

    /// How long a session stays pinned to its account between turns (matches server KV-cache lifetime).
    public let pinTTL: TimeInterval
    /// Recent activity window used to treat a pinned session (e.g. running local tools between turns) as active load.
    public let activeLoadWindow: TimeInterval
    private let maxPins: Int

    public init(pinTTL: TimeInterval = 1800, activeLoadWindow: TimeInterval = 120, maxPins: Int = 512) {
        self.pinTTL = pinTTL
        self.activeLoadWindow = activeLoadWindow
        self.maxPins = max(1, maxPins)
    }

    /// Computes ordered candidate IDs for `sessionKey` and atomically reserves the top candidate
    /// so simultaneous Turn-1 requests from parallel subagents fan out cleanly instead of piling onto one account.
    public func selectAndReserve(
        sessionKey: String,
        candidates: [Candidate],
        balanced: Bool,
        allowCrossPaidTierPin: Bool = false,
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> (orderedIds: [String], hadPriorPin: Bool) {
        guard balanced else { return (candidates.map(\.id), false) }
        return lock.withLock {
            selectLocked(sessionKey, candidates, allowCrossPaidTierPin, now, retry: false)
        }
    }

    /// Select and acquire in one critical section. No reservation exists before the caller can install its defer.
    func acquire(sessionKey: String, candidates: [Candidate], crossPaid: Bool = false, retry: Bool = false,
                 now: TimeInterval = Date().timeIntervalSince1970) -> (id: String, attempt: Attempt?)? {
        lock.withLock {
            let selection = selectLocked(sessionKey, candidates, crossPaid, now, retry: retry)
            guard let id = selection.orderedIds.first else { return nil }
            guard var pin = pins[sessionKey], pin.accountId == id,
                  candidates.contains(where: { $0.id == id && $0.isHealthy }) else { return (id, nil) }
            sequence &+= 1
            pin.holders += 1
            pins[sessionKey] = pin
            return (id, Attempt(sessionKey: sessionKey, accountId: id, generation: pin.generation, sequence: sequence))
        }
    }

    enum Outcome { case cancelled, failed, succeeded }

    func finish(_ attempt: Attempt?, _ outcome: Outcome, now: TimeInterval = Date().timeIntervalSince1970) {
        guard let attempt else { return }
        lock.withLock {
            guard var pin = pins[attempt.sessionKey], pin.generation == attempt.generation,
                  pin.accountId == attempt.accountId else { return }
            pin.holders -= 1
            switch outcome {
            case .succeeded:
                pin.lastSuccess = max(pin.lastSuccess, attempt.sequence)
                pin.confirmed = true
                pin.lastSeenAt = now
            case .failed where pin.lastSuccess < attempt.sequence:
                pins.removeValue(forKey: attempt.sessionKey)
                return
            default: break
            }
            pins[attempt.sessionKey] = pin.confirmed || pin.holders > 0 ? pin : nil
            enforceCapLocked()
        }
    }

    private func selectLocked(_ sessionKey: String, _ candidates: [Candidate], _ allowCrossPaidTierPin: Bool,
                              _ now: TimeInterval, retry: Bool) -> (orderedIds: [String], hadPriorPin: Bool) {
        pruneLocked(now: now)
        let healthy = candidates.filter(\.isHealthy)
        let topTier = healthy.map(\.tierBand).max()
        let prior = pins[sessionKey]?.accountId
        let pinned = healthy.first { candidate in
            candidate.id == prior && (candidate.tierBand == topTier ||
                (allowCrossPaidTierPin && candidate.tierBand >= 1000 && (topTier ?? 0) >= 1000))
        }

        // A running conversation is already in pins. Only additional concurrent turns add extra load.
        var load: [String: Int] = [:]
        for (key, entry) in pins where key != sessionKey && (entry.holders > 0 || entry.lastSeenAt >= now - activeLoadWindow) {
            load[entry.accountId, default: 0] += max(1, entry.holders)
        }
        let ranked = healthy.filter { $0.id != pinned?.id }.sorted { a, b in
            if a.tierBand != b.tierBand { return a.tierBand > b.tierBand }
            let left = max(load[a.id] ?? 0, inFlight[a.id] ?? 0)
            let right = max(load[b.id] ?? 0, inFlight[b.id] ?? 0)
            if left == 0 || right == 0 {
                if left != right { return left == 0 }
                if a.isPreferred != b.isPreferred { return a.isPreferred }
            } else {
                let scoreA = Double(left + 1) / Double(max(5, a.remainingPercent))
                let scoreB = Double(right + 1) / Double(max(5, b.remainingPercent))
                if scoreA != scoreB { return scoreA < scoreB }
                if left != right { return left < right }
            }
            if a.remainingPercent != b.remainingPercent { return a.remainingPercent > b.remainingPercent }
            if a.isPreferred != b.isPreferred { return a.isPreferred }
            return a.sortKey < b.sortKey
        }
        var ids = ranked.map(\.id)
        if let pinned {
            ids.insert(pinned.id, at: 0)
            pins[sessionKey]?.lastSeenAt = now
        } else if !retry || prior == nil {
            // A retry sees only a subset. Don't displace a concurrent winner outside that subset.
            pins[sessionKey] = ranked.first.map { PinEntry(accountId: $0.id, lastSeenAt: now, confirmed: false) }
            enforceCapLocked(protecting: sessionKey)
        }
        ids.append(contentsOf: candidates.filter { !$0.isHealthy }.map(\.id))
        return (ids, pinned != nil)
    }

    public func beginAttempt(accountId: String, sessionKey: String, now: TimeInterval = Date().timeIntervalSince1970) {
        lock.withLock {
            inFlight[accountId, default: 0] += 1
            if pins[sessionKey]?.accountId == accountId {
                pins[sessionKey]?.lastSeenAt = now
            } else if pins[sessionKey] == nil {
                pins[sessionKey] = PinEntry(accountId: accountId, lastSeenAt: now, confirmed: false)
                enforceCapLocked()
            }
        }
    }

    public func endAttempt(accountId: String) {
        lock.withLock {
            let next = (inFlight[accountId] ?? 0) - 1
            if next > 0 {
                inFlight[accountId] = next
            } else {
                inFlight.removeValue(forKey: accountId)
            }
        }
    }

    public func confirmPin(sessionKey: String, accountId: String, now: TimeInterval = Date().timeIntervalSince1970) {
        lock.withLock {
            guard pins[sessionKey]?.accountId == accountId else { return }
            pins[sessionKey]?.confirmed = true
            pins[sessionKey]?.lastSeenAt = now
        }
    }

    public func releasePin(sessionKey: String, ifPinnedTo accountId: String? = nil, onlyIfUnconfirmed: Bool = false) {
        lock.withLock {
            guard let entry = pins[sessionKey] else { return }
            if let accountId, entry.accountId != accountId { return }
            if onlyIfUnconfirmed && entry.confirmed { return }
            pins.removeValue(forKey: sessionKey)
        }
    }

    /// Returns currently active session count per account (recent pinned sessions within `activeLoadWindow` or in-flight).
    public func activeSessionCounts(now: TimeInterval = Date().timeIntervalSince1970) -> [String: Int] {
        lock.withLock {
            pruneLocked(now: now)
            let cutoff = now - activeLoadWindow
            var counts: [String: Int] = [:]
            for (_, entry) in pins where entry.holders > 0 || entry.lastSeenAt >= cutoff {
                counts[entry.accountId, default: 0] += 1
            }
            for (accountId, active) in inFlight where active > 0 {
                counts[accountId] = max(counts[accountId] ?? 0, active)
            }
            return counts
        }
    }

    public func reset() {
        lock.withLock {
            pins.removeAll()
            inFlight.removeAll()
        }
    }

    private func pruneLocked(now: TimeInterval) {
        let cutoff = now - pinTTL
        pins = pins.filter { $0.value.holders > 0 || $0.value.lastSeenAt >= cutoff }
    }

    private func enforceCapLocked(protecting key: String? = nil) {
        guard pins.count > maxPins else { return }
        let idle = pins.filter { $0.key != key && $0.value.holders == 0 }
        for entry in idle.sorted(by: { $0.value.lastSeenAt < $1.value.lastSeenAt }).prefix(pins.count - maxPins) {
            pins.removeValue(forKey: entry.key)
        }
    }

    func retainAccounts(_ ids: Set<String>) {
        lock.withLock { pins = pins.filter { ids.contains($0.value.accountId) } }
    }
}

// MARK: - Local Proxy Server

public final class LocalProxyServer: @unchecked Sendable {
    private let lock = NSLock()
    private let ioQueue = DispatchQueue(label: "com.nelkio.openagmanager.proxy.io", qos: .userInitiated, attributes: .concurrent)
    private var listener: NWListener?
    private var running: Bool = false
    private var startEpoch: UInt64 = 0
    private var pendingStartEpoch: UInt64?
    private var pendingListener: NWListener?
    private var listenerCancelled: DispatchSemaphore?
    private var currentConfig: ProxyConfig
    private var currentAccounts: [ManagedAccount]
    private var currentCodexModels: [CatalogModel]
    private var boundPort: UInt16 = 0
    private var activeConnections: [UUID: (client: AsyncClientConnection, task: Task<Void, Never>)] = [:]
    private struct AccountRefresh {
        let id: UUID
        let email: String
        let original: OAuthTokenData
        let rejected: String?
        let task: Task<OAuthTokenData, Error>
    }
    private var inFlightAccountRefreshes: [String: AccountRefresh] = [:]
    private let lifecycleQueue = DispatchQueue(label: "com.nelkio.openagmanager.proxy.lifecycle")
    /// Per-(accountId, conversation) sticky routing token returned by Codex via `x-codex-turn-state`.
    private struct TurnKey: Hashable { let account: String; let session: String }
    private var codexTurnStates: [TurnKey: (token: String, updatedAt: Date, sequence: UInt64)] = [:]
    private var turnSequence: UInt64 = 0
    /// Per-model-group sticky Antigravity account ID (used when session load balancing is turned off).
    private var stickyAntigravityAccountByGroup: [String: String] = [:]
    /// Per-session KV-cache-preserving load balancers for Codex and Antigravity pools.
    private final class Pools: Sendable {
        let codex: SessionAccountBalancer
        let antigravity: SessionAccountBalancer

        init(codex: SessionAccountBalancer = .init(), antigravity: SessionAccountBalancer = .init()) {
            self.codex = codex
            self.antigravity = antigravity
        }
    }
    private var pools = Pools()

    // Late completions and retries can only mutate detached balancers.
    private func resetRoutingLocked() {
        pools = Pools()
        codexTurnStates.removeAll()
        stickyAntigravityAccountByGroup.removeAll()
    }
    private let codexStore: CodexAuthStore
    private let codexResponsesURL: URL
    private let antigravityEndpoint: URL?
    private let refreshToken: @Sendable (String) async throws -> OAuthTokenData

    public var onRequestLog: (@Sendable (ProxyRequestLog) -> Void)?
    public var onAccountTokenRefreshed: (@Sendable (ManagedAccount) -> Void)?
    /// Updated account, original refresh token and (for a forced refresh) rejected access token.
    public var onAccountTokenRefreshedWithExpected: (@Sendable (ManagedAccount, String, String?) -> Void)?
    public var onCodexAccountsChanged: (@Sendable () -> Void)?
    public var onUnexpectedStop: (@Sendable (String) -> Void)?

    public func activeCodexSessionCounts() -> [String: Int] {
        lock.withLock { pools.codex }.activeSessionCounts()
    }

    public func updateCodexEligibility(_ accounts: [CodexAccount]) {
        lock.withLock { pools.codex }.retainAccounts(Set(accounts.filter { $0.isHealthyForUse() }.map(\.id)))
    }

    public func activeAntigravitySessionCounts() -> [String: Int] {
        lock.withLock { pools.antigravity }.activeSessionCounts()
    }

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
        cfg.timeoutIntervalForRequest = 600
        cfg.timeoutIntervalForResource = 3600
        cfg.httpShouldSetCookies = false
        cfg.httpCookieStorage = nil
        cfg.urlCache = nil
        return URLSession(configuration: cfg)
    }()

    public convenience init(
        config: ProxyConfig = ProxyConfig(),
        accounts: [ManagedAccount] = [],
        codexModels: [CatalogModel] = [],
        codexStore: CodexAuthStore = CodexAuthStore(),
        codexResponsesURL: URL = CodexAuthStore.responsesEndpoint
    ) {
        self.init(config: config, accounts: accounts, codexModels: codexModels, codexStore: codexStore,
                  codexResponsesURL: codexResponsesURL, antigravityEndpoint: nil)
    }

    init(config: ProxyConfig, accounts: [ManagedAccount], codexModels: [CatalogModel] = [],
         codexStore: CodexAuthStore = CodexAuthStore(), codexResponsesURL: URL = CodexAuthStore.responsesEndpoint,
         antigravityEndpoint: URL?, refreshToken: @escaping @Sendable (String) async throws -> OAuthTokenData = {
             try await GoogleAPIClient.refreshAccessToken(refreshToken: $0)
         }) {
        self.refreshToken = refreshToken
        self.antigravityEndpoint = antigravityEndpoint
        self.currentConfig = config
        self.currentAccounts = accounts
        self.currentCodexModels = codexModels
        self.codexStore = codexStore
        self.codexResponsesURL = codexResponsesURL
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
        if config.sessionLoadBalancing != currentConfig.sessionLoadBalancing {
            resetRoutingLocked()
        } else if currentConfig.codexEnabled != config.codexEnabled || currentConfig.antigravityEnabled != config.antigravityEnabled {
            let codexChanged = currentConfig.codexEnabled != config.codexEnabled
            let agChanged = currentConfig.antigravityEnabled != config.antigravityEnabled
            pools = Pools(codex: codexChanged ? SessionAccountBalancer() : pools.codex,
                          antigravity: agChanged ? SessionAccountBalancer() : pools.antigravity)
            if codexChanged { codexTurnStates.removeAll() }
            if agChanged { stickyAntigravityAccountByGroup.removeAll() }
        }
        self.currentConfig = config
        lock.unlock()
    }

    public func updateAccounts(_ accounts: [ManagedAccount]) {
        lock.lock()
        self.currentAccounts = accounts
        let obsolete = inFlightAccountRefreshes.filter { id, refresh in
            !accounts.contains { $0.id == id && $0.email == refresh.email && $0.isHealthyForUse && $0.token == refresh.original }
        }
        for id in obsolete.keys { inFlightAccountRefreshes[id] = nil }
        pools.antigravity.retainAccounts(Set(accounts.filter(\.isHealthyForUse).map(\.id)))
        lock.unlock()
        for refresh in obsolete.values { refresh.task.cancel() }
    }

    public func updateCodexModels(_ models: [CatalogModel]) {
        lock.lock()
        self.currentCodexModels = models
        lock.unlock()
    }

    private func snapshotState() -> (ProxyConfig, [ManagedAccount], [CatalogModel], Pools) {
        lock.withLock { (currentConfig, currentAccounts, currentCodexModels, pools) }
    }

    // MARK: - Start / Stop

    public func startAsync(port: Int? = nil) async throws {
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            lifecycleQueue.async { continuation.resume(with: Result { try self.start(port: port) }) }
        }
    }

    public func stopAsync() async {
        await withCheckedContinuation { continuation in
            lifecycleQueue.async {
                self.stop()
                continuation.resume()
            }
        }
    }

    public func start(port overridePort: Int? = nil) throws {
        lock.lock()
        if running || pendingStartEpoch != nil {
            lock.unlock()
            throw LocalProxyError.alreadyRunning
        }
        startEpoch &+= 1
        let myEpoch = startEpoch
        pendingStartEpoch = myEpoch
        let targetPort = overridePort ?? currentConfig.port
        lock.unlock()

        defer {
            lock.withLock {
                if pendingStartEpoch == myEpoch {
                    pendingStartEpoch = nil
                    pendingListener = nil
                    listenerCancelled = nil
                }
            }
        }

        let params = NWParameters.tcp
        params.allowLocalEndpointReuse = true
        let nwPort: NWEndpoint.Port
        if targetPort == 0 {
            nwPort = .any
        } else if let p = NWEndpoint.Port(rawValue: UInt16(clamping: targetPort)) {
            nwPort = p
        } else {
            throw LocalProxyError.bindFailed(port: targetPort, reason: "Invalid port")
        }
        params.requiredLocalEndpoint = .hostPort(host: .ipv4(.loopback), port: nwPort)

        let newListener: NWListener
        do {
            newListener = try NWListener(using: params)
        } catch {
            throw LocalProxyError.bindFailed(port: targetPort, reason: error.localizedDescription)
        }

        final class StartResultBox: @unchecked Sendable {
            let lock = NSLock()
            var resolved = false
            var boundPort: UInt16 = 0
            var errorMessage: String? = nil
            var postReadyError: String?
        }

        let cancelled = DispatchSemaphore(value: 0)
        let startSem = DispatchSemaphore(value: 0)
        let box = StartResultBox()

        newListener.stateUpdateHandler = { [weak self, weak newListener] state in
            switch state {
            case .ready:
                let actualPort = newListener?.port?.rawValue ?? 0
                box.lock.lock()
                if !box.resolved {
                    box.resolved = true
                    box.boundPort = actualPort
                    box.lock.unlock()
                    startSem.signal()
                } else {
                    box.lock.unlock()
                }
            case .failed(let err):
                box.lock.lock()
                let wasResolved = box.resolved
                if !box.resolved {
                    box.resolved = true
                    box.errorMessage = err.localizedDescription
                    box.lock.unlock()
                    startSem.signal()
                } else {
                    box.postReadyError = err.localizedDescription
                    box.lock.unlock()
                }
                if wasResolved, let failedListener = newListener {
                    self?.handleListenerFailed(failedListener, reason: err.localizedDescription)
                }
            case .cancelled:
                cancelled.signal()
                box.lock.lock()
                if !box.resolved {
                    box.resolved = true
                    box.errorMessage = "Listener cancelled"
                    box.lock.unlock()
                    startSem.signal()
                } else {
                    box.lock.unlock()
                }
            default:
                break
            }
        }

        newListener.newConnectionHandler = { [weak self] nwConn in
            guard let self else {
                nwConn.cancel()
                return
            }
            self.registerConnection(nwConn, epoch: myEpoch)
        }

        lock.lock()
        guard startEpoch == myEpoch else {
            lock.unlock()
            newListener.cancel()
            throw LocalProxyError.bindFailed(port: targetPort, reason: "Proxy stopped during startup")
        }
        pendingListener = newListener
        listenerCancelled = cancelled
        newListener.start(queue: ioQueue)
        lock.unlock()

        if startSem.wait(timeout: .now() + 5) == .timedOut {
            newListener.cancel()
            throw LocalProxyError.bindFailed(port: targetPort, reason: "Timed out waiting for listener")
        }

        lock.lock()
        box.lock.lock()
        guard startEpoch == myEpoch, box.errorMessage == nil, box.postReadyError == nil else {
            let reason = box.errorMessage ?? box.postReadyError ?? "Proxy stopped during startup"
            box.lock.unlock()
            lock.unlock()
            newListener.cancel()
            throw LocalProxyError.bindFailed(port: targetPort, reason: reason)
        }
        listener = newListener
        boundPort = box.boundPort
        running = true
        pendingStartEpoch = nil
        pendingListener = nil
        box.lock.unlock()
        lock.unlock()
    }

    private func registerConnection(_ connection: NWConnection, epoch: UInt64) {
        lock.lock()
        defer { lock.unlock() }
        guard running, startEpoch == epoch else {
            connection.cancel()
            return
        }
        let id = UUID()
        let client = AsyncClientConnection(connection: connection, queue: ioQueue)
        let task = Task(priority: .userInitiated) { [weak self] in
            defer { self?.unregisterConnection(id: id) }
            guard let self, !Task.isCancelled else {
                client.close()
                return
            }
            await self.handleConnection(client)
        }
        client.onClose { task.cancel() }
        activeConnections[id] = (client, task)
    }

    private func unregisterConnection(id: UUID) {
        lock.lock()
        activeConnections.removeValue(forKey: id)
        lock.unlock()
    }

    private func handleListenerFailed(_ failedListener: NWListener, reason: String) {
        teardown(failedListener: failedListener, reason: reason)
    }

    public func stop() {
        teardown(failedListener: nil, reason: nil)
    }

    private func teardown(failedListener: NWListener?, reason: String?) {
        lock.lock()
        if let failedListener, listener !== failedListener || !running {
            lock.unlock()
            return
        }
        let callback = onUnexpectedStop
        startEpoch &+= 1
        let activeListener = listener ?? pendingListener
        let cancelled = listenerCancelled
        listener = nil
        pendingListener = nil
        listenerCancelled = nil
        running = false
        pendingStartEpoch = nil
        boundPort = 0
        let conns = Array(activeConnections.values)
        activeConnections.removeAll()
        let refreshes = Array(inFlightAccountRefreshes.values)
        inFlightAccountRefreshes.removeAll()
        resetRoutingLocked()
        lock.unlock()

        activeListener?.cancel()
        for conn in conns {
            conn.task.cancel()
            conn.client.close()
        }
        for refresh in refreshes {
            refresh.task.cancel()
        }
        // Network.framework releases the bound socket asynchronously.
        if let reason { callback?(reason) }
        else { _ = cancelled?.wait(timeout: .now() + 1.5) }
    }

    deinit {
        stop()
    }

    // MARK: - Upstream Buffered Streaming Helper

    private struct UpstreamBody {
        let chunks: AsyncThrowingStream<Data, Error>
        let delegate: UpstreamStreamDelegate
    }

    private func openUpstreamStream(for request: URLRequest, client: AsyncClientConnection,
                                    account: ManagedAccount? = nil) async throws -> (Int, [String: String], UpstreamBody) {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = 600
        cfg.timeoutIntervalForResource = 3600
        cfg.httpShouldSetCookies = false
        cfg.httpCookieStorage = nil
        cfg.urlCache = nil
        let delegate = UpstreamStreamDelegate()
        let session = URLSession(configuration: cfg, delegate: delegate, delegateQueue: nil)
        let task = session.dataTask(with: request)

        client.observeUpstream(delegate)
        return try await withTaskCancellationHandler {
            let (status, headers, chunks) = try await withCheckedThrowingContinuation { cont in
                delegate.attach(task: task, responseContinuation: cont)
                // Serialize credential revalidation and the request handoff with updateAccounts().
                if let account {
                    let sent = lock.withLock {
                        guard !Task.isCancelled, currentAccounts.contains(where: {
                            $0.id == account.id && $0.email == account.email && $0.isHealthyForUse && $0.token == account.token
                        }) else { return false }
                        task.resume()
                        return true
                    }
                    if !sent { delegate.cancel(); session.invalidateAndCancel() }
                } else { task.resume() }
            }
            return (status, headers, UpstreamBody(chunks: chunks, delegate: delegate))
        } onCancel: {
            delegate.cancel()
            session.invalidateAndCancel()
        }
    }

    private enum SSEAction { case proceed, terminal, downstreamClosed, upstreamError }

    struct SSEParser {
        private var line = Data()
        private var event = Data()
        private var afterCR = false
        private var hasData = false
        private let maxLineBytes = 16 * 1024 * 1024
        private let maxEventBytes = 32 * 1024 * 1024
        var atEventBoundary: Bool { line.isEmpty && !hasData && !afterCR }

        mutating func finish() throws -> Data? {
            let end = Data("\n\n".utf8)
            var cursor = end.startIndex
            return try next(in: end, cursor: &cursor)
        }

        mutating func next(in chunk: Data, cursor: inout Data.Index) throws -> Data? {
            while cursor < chunk.endIndex {
                if afterCR {
                    afterCR = false
                    if chunk[cursor] == 10 { cursor += 1; continue }
                }
                let end = chunk[cursor...].firstIndex { $0 == 10 || $0 == 13 } ?? chunk.endIndex
                guard end - cursor <= maxLineBytes - line.count else { throw URLError(.dataLengthExceedsMaximum) }
                line.append(chunk[cursor..<end])
                cursor = end
                if end == chunk.endIndex { break }
                afterCR = chunk[end] == 13
                cursor += 1
                if line.isEmpty {
                    guard hasData else { continue }
                    hasData = false
                    let payload = event
                    event = Data()
                    if !payload.isEmpty { return payload }
                } else {
                    defer { line.removeAll(keepingCapacity: true) }
                    guard line.starts(with: "data:".utf8) || line.elementsEqual("data".utf8) else { continue }
                    var value = line.dropFirst(5)
                    if value.first == 32 { value = value.dropFirst() }
                    if hasData { event.append(10) }
                    guard value.count <= maxEventBytes - event.count else { throw URLError(.dataLengthExceedsMaximum) }
                    event.append(value)
                    hasData = true
                }
            }
            return nil
        }
    }

    private static func streamSSEPayloads(
        from stream: UpstreamBody, client: AsyncClientConnection,
        onPayload: (Data) async throws -> SSEAction
    ) async throws -> SSEAction {
        var parser = SSEParser()
        for try await chunk in stream.chunks {
            defer { stream.delegate.consumed(chunk.count) }
            var cursor = chunk.startIndex
            while let payload = try parser.next(in: chunk, cursor: &cursor) {
                if client.isClosed || Task.isCancelled { return .downstreamClosed }
                let action = try await onPayload(payload)
                if action != .proceed { return action }
            }
        }
        // Some compatible servers end a final data line with EOF instead of a blank line.
        if !client.isClosed && !Task.isCancelled {
            if let payload = try parser.finish() { return try await onPayload(payload) }
        }
        return client.isClosed || Task.isCancelled ? .downstreamClosed : .proceed
    }

    private static func collectErrorBody(from stream: UpstreamBody, limit: Int = 65536) async -> Data {
        var out = Data()
        do {
            for try await chunk in stream.chunks {
                defer { stream.delegate.consumed(chunk.count) }
                out.append(chunk)
                if out.count >= limit { break }
            }
        } catch {
            // ignore error while draining error body
        }
        return out
    }

    // MARK: - Usage Telemetry Extraction

    struct UsageTracker {
        var inputTokens: Int?
        var outputTokens: Int?
        var cacheReadTokens: Int?
        var cacheWriteTokens: Int?
        var reasoningTokens: Int?
        var firstTokenAt: CFAbsoluteTime?
        var firstResponseAt: CFAbsoluteTime?
        var sawCodexTerminal = false
        var generationStarted = false
        private var isAnthropicCacheAccounting: Bool = false
        private var anthropicBaseInput: Int?

        mutating func markFirstTokenIfNeeded() {
            if firstTokenAt == nil {
                firstTokenAt = CFAbsoluteTimeGetCurrent()
            }
        }

        mutating func markFirstResponseIfNeeded() {
            if firstResponseAt == nil {
                firstResponseAt = CFAbsoluteTimeGetCurrent()
            }
        }

        func ttftMs(from startTime: CFAbsoluteTime) -> Int? {
            guard let first = firstTokenAt ?? firstResponseAt else { return nil }
            return max(0, Int((first - startTime) * 1000))
        }

        mutating func absorbJSON(_ data: Data, detectFirstToken: Bool = false) {
            guard let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any] else { return }
            absorbDict(obj, detectFirstToken: detectFirstToken)
        }

        mutating func absorbDict(_ obj: [String: Any], detectFirstToken: Bool = false) {
            if detectFirstToken {
                detectFirstTokenEvent(obj)
            }

            if CodexTranslators.validTerminal(obj) { sawCodexTerminal = true }
            if let type = obj["type"] as? String, type.hasPrefix("response.") {
                if type.hasSuffix(".delta") || type.hasSuffix(".done") || type.hasSuffix(".added") || sawCodexTerminal {
                    generationStarted = true
                }
                if let response = obj["response"] as? [String: Any], (response["output"] as? [Any])?.isEmpty == false {
                    generationStarted = true
                }
            }
            // 1. Antigravity / Gemini: response.usageMetadata (or top-level usageMetadata)
            if let resp = obj["response"] as? [String: Any] {
                if let um = resp["usageMetadata"] as? [String: Any] {
                    absorbGeminiUsageMetadata(um)
                }
                // 2. Codex Responses API: response.usage
                if let u = resp["usage"] as? [String: Any] {
                    if let i = (u["input_tokens"] as? NSNumber)?.intValue, i >= 0 {
                        inputTokens = max(inputTokens ?? 0, i)
                    }
                    if let o = (u["output_tokens"] as? NSNumber)?.intValue, o >= 0 {
                        outputTokens = max(outputTokens ?? 0, o)
                    }
                    if let details = u["input_tokens_details"] as? [String: Any],
                       let cr = (details["cached_tokens"] as? NSNumber)?.intValue, cr > 0 {
                        cacheReadTokens = max(cacheReadTokens ?? 0, cr)
                    }
                    if let details = u["output_tokens_details"] as? [String: Any],
                       let r = (details["reasoning_tokens"] as? NSNumber)?.intValue, r > 0 {
                        reasoningTokens = max(reasoningTokens ?? 0, r)
                    }
                }
            }
            if let um = obj["usageMetadata"] as? [String: Any] {
                absorbGeminiUsageMetadata(um)
            }

            // 3. Anthropic message_start: message.usage
            if let msg = obj["message"] as? [String: Any], let u = msg["usage"] as? [String: Any] {
                isAnthropicCacheAccounting = true
                absorbAnthropicUsage(u)
            }

            // 4. Direct usage (OpenAI / DeepSeek / OpenRouter or Anthropic non-stream / message_delta)
            if let u = obj["usage"] as? [String: Any] {
                let hasAnthropicKeys = (u["cache_read_input_tokens"] != nil || u["cache_creation_input_tokens"] != nil)
                let isAnthropicEvent = hasAnthropicKeys
                    || (obj["type"] as? String) == "message_delta"
                    || (obj["type"] as? String) == "message"
                    || (isAnthropicCacheAccounting && u["prompt_tokens"] == nil)

                if isAnthropicEvent {
                    isAnthropicCacheAccounting = true
                    absorbAnthropicUsage(u)
                } else {
                    // OpenAI / DeepSeek / OpenRouter
                    if let details = (u["prompt_tokens_details"] as? [String: Any]) ?? (u["input_tokens_details"] as? [String: Any]),
                       let cr = (details["cached_tokens"] as? NSNumber)?.intValue, cr > 0 {
                        cacheReadTokens = max(cacheReadTokens ?? 0, cr)
                    }
                    // DeepSeek native prompt cache field
                    if let dsHit = (u["prompt_cache_hit_tokens"] as? NSNumber)?.intValue, dsHit > 0 {
                        cacheReadTokens = max(cacheReadTokens ?? 0, dsHit)
                    }
                    if let details = (u["completion_tokens_details"] as? [String: Any]) ?? (u["output_tokens_details"] as? [String: Any]),
                       let r = (details["reasoning_tokens"] as? NSNumber)?.intValue, r > 0 {
                        reasoningTokens = max(reasoningTokens ?? 0, r)
                    }
                    if let i = ((u["prompt_tokens"] ?? u["input_tokens"]) as? NSNumber)?.intValue, i >= 0 {
                        inputTokens = max(inputTokens ?? 0, i)
                    } else if let dsHit = (u["prompt_cache_hit_tokens"] as? NSNumber)?.intValue,
                              let dsMiss = (u["prompt_cache_miss_tokens"] as? NSNumber)?.intValue {
                        inputTokens = max(inputTokens ?? 0, dsHit + dsMiss)
                    }
                    if let o = ((u["completion_tokens"] ?? u["output_tokens"]) as? NSNumber)?.intValue, o >= 0 {
                        outputTokens = max(outputTokens ?? 0, o)
                    }
                }
            }
        }

        private mutating func absorbAnthropicUsage(_ u: [String: Any]) {
            if let cr = (u["cache_read_input_tokens"] as? NSNumber)?.intValue, cr > 0 {
                cacheReadTokens = max(cacheReadTokens ?? 0, cr)
            }
            if let cw = (u["cache_creation_input_tokens"] as? NSNumber)?.intValue, cw > 0 {
                cacheWriteTokens = max(cacheWriteTokens ?? 0, cw)
            }
            if let baseIn = (u["input_tokens"] as? NSNumber)?.intValue, baseIn >= 0 {
                // Guard against trailing message_delta sending input_tokens: 0 and clobbering message_start
                if baseIn > 0 || anthropicBaseInput == nil {
                    anthropicBaseInput = baseIn
                }
            }
            if anthropicBaseInput != nil || cacheReadTokens != nil || cacheWriteTokens != nil {
                let recomputed = (anthropicBaseInput ?? 0) + (cacheReadTokens ?? 0) + (cacheWriteTokens ?? 0)
                inputTokens = max(inputTokens ?? 0, recomputed)
            }
            if let o = (u["output_tokens"] as? NSNumber)?.intValue, o > 0 {
                outputTokens = max(outputTokens ?? 0, o)
            } else if let o = (u["output_tokens"] as? NSNumber)?.intValue, o == 0, outputTokens == nil {
                outputTokens = 0
            }
            if let r = (u["thinking_tokens"] as? NSNumber)?.intValue, r > 0 {
                reasoningTokens = max(reasoningTokens ?? 0, r)
            }
        }

        private mutating func absorbGeminiUsageMetadata(_ um: [String: Any]) {
            let p = (um["promptTokenCount"] as? NSNumber)?.intValue
            let c = (um["candidatesTokenCount"] as? NSNumber)?.intValue
            let th = (um["thoughtsTokenCount"] as? NSNumber)?.intValue
            let tot = (um["totalTokenCount"] as? NSNumber)?.intValue
            let cr = (um["cachedContentTokenCount"] as? NSNumber)?.intValue

            if let p, p >= 0 {
                inputTokens = max(inputTokens ?? 0, p)
            }
            if let cr, cr > 0 {
                cacheReadTokens = max(cacheReadTokens ?? 0, cr)
            }
            if let th, th > 0 {
                reasoningTokens = max(reasoningTokens ?? 0, th)
            }

            if let c {
                let thVal = th ?? 0
                let totalOut: Int
                if thVal > 0 {
                    if let tot, let p, p > 0, (p + c) == tot {
                        // Variant where candidatesTokenCount already includes thoughts
                        totalOut = c
                    } else {
                        // Standard Gemini / Vertex / Antigravity: thoughtsTokenCount is separate from candidatesTokenCount
                        totalOut = c + thVal
                    }
                } else {
                    totalOut = c
                }
                outputTokens = max(outputTokens ?? 0, totalOut)
            } else if let th, th > 0 {
                outputTokens = max(outputTokens ?? 0, th)
            }
        }

        private mutating func detectFirstTokenEvent(_ obj: [String: Any]) {
            guard firstTokenAt == nil else { return }

            if let type = obj["type"] as? String {
                switch type {
                case "ping":
                    return
                case "message_start", "response.created", "response.in_progress":
                    markFirstResponseIfNeeded()
                    return
                case "content_block_delta":
                    markFirstTokenIfNeeded()
                    return
                case "content_block_start":
                    if let cb = obj["content_block"] as? [String: Any],
                       (cb["type"] as? String) == "tool_use" {
                        markFirstTokenIfNeeded()
                    }
                    return
                case "response.output_text.delta",
                     "response.reasoning_summary_text.delta",
                     "response.function_call_arguments.delta":
                    if let d = obj["delta"] as? String, !d.isEmpty {
                        markFirstTokenIfNeeded()
                    }
                    return
                case "response.output_item.added":
                    if let item = obj["item"] as? [String: Any],
                       (item["type"] as? String) == "function_call" {
                        markFirstTokenIfNeeded()
                    }
                    return
                default:
                    break
                }
            }

            // OpenAI Chat Completions streaming chunk
            if let choices = obj["choices"] as? [[String: Any]], let first = choices.first,
               let delta = first["delta"] as? [String: Any] {
                if let c = delta["content"] as? String, !c.isEmpty {
                    markFirstTokenIfNeeded()
                } else if let r = (delta["reasoning_content"] as? String) ?? (delta["reasoning"] as? String), !r.isEmpty {
                    markFirstTokenIfNeeded()
                } else if let tcs = delta["tool_calls"] as? [[String: Any]], !tcs.isEmpty {
                    markFirstTokenIfNeeded()
                } else if delta["role"] != nil {
                    markFirstResponseIfNeeded()
                }
                return
            }

            // Antigravity / Gemini streaming chunk
            let resp = (obj["response"] as? [String: Any]) ?? obj
            if let candidates = resp["candidates"] as? [[String: Any]],
               let content = candidates.first?["content"] as? [String: Any],
               let parts = content["parts"] as? [[String: Any]] {
                for p in parts {
                    if let t = p["text"] as? String, !t.isEmpty {
                        markFirstTokenIfNeeded()
                        return
                    }
                    if p["functionCall"] != nil {
                        markFirstTokenIfNeeded()
                        return
                    }
                }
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

    private func handleConnection(_ client: AsyncClientConnection) async {
        let startTime = CFAbsoluteTimeGetCurrent()
        guard let req = await readHTTPRequest(from: client) else {
            if !client.isClosed {
                await writeJSONResponse(to: client, status: 400, body: Data("{\"error\":\"Malformed or incomplete HTTP request\"}".utf8))
            }
            await client.finishAndClose()
            return
        }

        let cleanPath = req.path.components(separatedBy: "?").first ?? req.path
        let (config, accounts, codexModels, routing) = snapshotState()
        guard !Task.isCancelled, !client.isClosed else { return }

        if req.method == "OPTIONS" {
            await writeRawResponse(
                to: client,
                status: 204,
                statusText: "No Content",
                headers: [
                    "Allow": "GET, POST, OPTIONS"
                ],
                body: Data()
            )
            await client.finishAndClose()
            return
        }

        // Health check (always open locally)
        if req.method == "GET" && (cleanPath == "/health" || cleanPath == "/") {
            let healthyCount = accounts.filter(\.isHealthyForUse).count
            let codexSessions = routing.codex.activeSessionCounts()
            let respObj: [String: Any] = [
                "status": "ok",
                "port": Int(activePort),
                "accounts": accounts.count,
                "healthy_accounts": healthyCount,
                "session_load_balancing": config.sessionLoadBalancing,
                "codex_active_sessions": codexSessions,
                "antigravity_active_sessions": routing.antigravity.activeSessionCounts()
            ]
            let data = (try? JSONSerialization.data(withJSONObject: respObj)) ?? Data("{\"status\":\"ok\"}".utf8)
            await writeJSONResponse(to: client, status: 200, body: data)
            await client.finishAndClose()
            return
        }

        // Optional API key check
        if config.requireAuth {
            let provided = extractAPIKey(from: req.headers)
            if !config.hasValidAuthentication || provided != config.apiKey {
                await writeErrorJSON(to: client, status: 401, message: "Invalid API key", isAnthropic: cleanPath.contains("messages"))
                await client.finishAndClose()
                return
            }
        }

        // GET /v1/models and GET /v1/models/:id
        if req.method == "GET" && (cleanPath == "/v1/models" || cleanPath == "/models") {
            let data = ProxyTranslators.buildModelsListResponse(accounts: accounts, config: config, codexModels: codexModels)
            await writeJSONResponse(to: client, status: 200, body: data)
            await client.finishAndClose()
            return
        }
        if req.method == "GET" && (cleanPath.hasPrefix("/v1/models/") || cleanPath.hasPrefix("/models/")) {
            let rawModelId: String
            if cleanPath.hasPrefix("/v1/models/") {
                rawModelId = String(cleanPath.dropFirst("/v1/models/".count))
            } else {
                rawModelId = String(cleanPath.dropFirst("/models/".count))
            }
            let modelId = (rawModelId.removingPercentEncoding ?? rawModelId)
                .trimmingCharacters(in: CharacterSet(charactersIn: "/"))
            let catalog = config.catalogModels(accounts: accounts, codexModels: codexModels)
            if let found = catalog.first(where: { $0.id.lowercased() == modelId.lowercased() }) {
                let obj: [String: Any] = [
                    "id": found.id,
                    "object": "model",
                    "type": "model",
                    "display_name": "\(found.name) · \(found.providerLabel)",
                    "created": Int(Date().timeIntervalSince1970),
                    "owned_by": found.providerLabel
                ]
                let data = (try? JSONSerialization.data(withJSONObject: obj, options: [.withoutEscapingSlashes])) ?? Data("{}".utf8)
                await writeJSONResponse(to: client, status: 200, body: data)
                await client.finishAndClose()
                return
            }
            await writeErrorJSON(to: client, status: 404, message: "Model not found: \(modelId)", isAnthropic: false)
            await client.finishAndClose()
            return
        }

        // POST /v1/messages/count_tokens (Claude Code helper)
        if req.method == "POST" && (cleanPath == "/v1/messages/count_tokens" || cleanPath == "/messages/count_tokens") {
            let est = Self.estimateTokensExcludingBase64(req.body)
            await writeJSONResponse(to: client, status: 200, body: Data("{\"input_tokens\":\(est)}".utf8))
            await client.finishAndClose()
            return
        }

        let isAnthropic = (cleanPath == "/v1/messages" || cleanPath == "/messages")
        let isOpenAI = (cleanPath == "/v1/chat/completions" || cleanPath == "/chat/completions")

        guard req.method == "POST" && (isAnthropic || isOpenAI) else {
            await writeErrorJSON(to: client, status: 404, message: "Unsupported route: \(req.method) \(cleanPath)", isAnthropic: isAnthropic)
            await client.finishAndClose()
            return
        }

        guard let bodyObj = (try? JSONSerialization.jsonObject(with: req.body)) as? [String: Any] else {
            await writeErrorJSON(to: client, status: 400, message: "Invalid JSON body", isAnthropic: isAnthropic)
            await client.finishAndClose()
            return
        }

        // Local responses do not need a competing receive or liveness probes.
        client.observePeer()
        let requestedModel = (bodyObj["model"] as? String) ?? ""
        let requestedEffort = ProxyTranslators.extractRequestedEffort(from: bodyObj)
        let isStream = (bodyObj["stream"] as? Bool) == true
        let route = config.resolveRoute(for: requestedModel, codexModels: codexModels)

        if route.targetId == ProxyConfig.antigravityTargetId {
            guard config.antigravityEnabled else {
                await writeErrorJSON(to: client, status: 503, message: "Antigravity Account Pool is disabled", isAnthropic: isAnthropic)
                await client.finishAndClose()
                return
            }
            let resolvedModel = ProxyTranslators.resolveAntigravityModel(
                route.mappedModel,
                effort: requestedEffort,
                defaultModel: config.defaultAntigravityModel
            )
            await handleAntigravityRequest(
                client: client,
                bodyObj: bodyObj,
                originalHeaders: req.headers,
                requestedModel: requestedModel.isEmpty ? resolvedModel : requestedModel,
                resolvedModel: resolvedModel,
                isAnthropic: isAnthropic,
                isStream: isStream,
                accounts: accounts,
                routing: routing,
                balanced: config.sessionLoadBalancing,
                path: cleanPath,
                startTime: startTime
            )
        } else if route.targetId == ProxyConfig.codexTargetId {
            guard config.codexEnabled else {
                await writeErrorJSON(to: client, status: 503, message: "Native Codex backend is disabled", isAnthropic: isAnthropic)
                await client.finishAndClose()
                return
            }
            let resolvedModel = CodexTranslators.resolveCodexModel(
                route.mappedModel,
                defaultModel: config.defaultCodexModel,
                knownCodexModels: codexModels
            )
            await handleCodexRequest(
                client: client,
                bodyObj: bodyObj,
                originalHeaders: req.headers,
                requestedModel: requestedModel.isEmpty ? resolvedModel : requestedModel,
                resolvedModel: resolvedModel,
                requestedEffort: requestedEffort,
                isAnthropic: isAnthropic,
                isStream: isStream,
                routing: routing,
                balanced: config.sessionLoadBalancing,
                path: cleanPath,
                startTime: startTime
            )
        } else if let provider = config.provider(for: route.targetId) {
            await handleCustomProviderRequest(
                client: client,
                provider: provider,
                originalBodyObj: bodyObj,
                originalHeaders: req.headers,
                requestedModel: requestedModel,
                mappedModel: route.mappedModel,
                requestedEffort: requestedEffort,
                isAnthropic: isAnthropic,
                isStream: isStream,
                path: cleanPath,
                rawPath: req.path,
                startTime: startTime
            )
        } else {
            await writeErrorJSON(to: client, status: 503, message: "No enabled upstream provider available", isAnthropic: isAnthropic)
        }

        await client.finishAndClose()
    }

    // MARK: - Antigravity Pool Execution (with automatic failover)

    func refreshGoogleAccountToken(_ candidate: ManagedAccount, force: Bool) async throws -> ManagedAccount {
        let resolution: (ManagedAccount, AccountRefresh?) = try lock.withLock {
            guard let cached = currentAccounts.first(where: { $0.id == candidate.id && $0.email == candidate.email && $0.isHealthyForUse }),
                  cached.token.refreshToken == candidate.token.refreshToken, !Task.isCancelled else { throw CancellationError() }
            if (!force || cached.token.accessToken != candidate.token.accessToken), !cached.token.isExpiredOrExpiringSoon {
                return (cached, nil)
            }
            if let existing = inFlightAccountRefreshes[candidate.id], existing.original == cached.token {
                return (cached, existing)
            }
            let refresh = AccountRefresh(id: UUID(), email: cached.email, original: cached.token,
                rejected: force ? candidate.token.accessToken : nil, task: Task { [refreshToken] in
                    try Task.checkCancellation()
                    return try await refreshToken(cached.token.refreshToken)
                })
            inFlightAccountRefreshes[candidate.id] = refresh
            return (cached, refresh)
        }
        guard let refresh = resolution.1 else { return resolution.0 }
        let result = await refresh.task.result
        // The first waiter to resume owns the commit, even if its client disconnected.
        // Siblings may only consume that exact committed credential.
        let (account, committed): (ManagedAccount, Bool) = try lock.withLock {
            let owner = inFlightAccountRefreshes[candidate.id]?.id == refresh.id
            if owner { inFlightAccountRefreshes[candidate.id] = nil }
            let refreshed = try result.get()
            guard !refresh.task.isCancelled,
                  let index = currentAccounts.firstIndex(where: { $0.id == candidate.id && $0.email == refresh.email && $0.isHealthyForUse }),
                  currentAccounts[index].token == (owner ? refresh.original : refreshed) else { throw CancellationError() }
            if owner { currentAccounts[index].token = refreshed }
            return (currentAccounts[index], owner)
        }
        guard isCurrent(account) else { throw CancellationError() }
        if committed {
            if let callback = onAccountTokenRefreshedWithExpected {
                callback(account, refresh.original.refreshToken, refresh.rejected)
            } else { onAccountTokenRefreshed?(account) }
        }
        try Task.checkCancellation()
        guard isCurrent(account) else { throw CancellationError() }
        return account
    }

    private static func antigravityErrorStatus(code: Int?, status: String?) -> Int {
        switch status?.uppercased() {
        case "RESOURCE_EXHAUSTED": return 429
        case "UNAUTHENTICATED": return 401
        case "PERMISSION_DENIED": return 403
        case "NOT_FOUND": return 404
        case "UNAVAILABLE": return 503
        case "INTERNAL": return 500
        case "INVALID_ARGUMENT": return 400
        case "DEADLINE_EXCEEDED": return 504
        default: break
        }
        switch code ?? 0 {
        case 8: return 429
        case 16: return 401
        case 7: return 403
        case 5: return 404
        case 14: return 503
        case 13: return 500
        case 3: return 400
        case 4: return 504
        case let http where (400..<600).contains(http): return http
        default: return 502
        }
    }

    private func handleAntigravityRequest(
        client: AsyncClientConnection,
        bodyObj: [String: Any],
        originalHeaders: [String: String] = [:],
        requestedModel: String,
        resolvedModel: String,
        isAnthropic: Bool,
        isStream: Bool,
        accounts: [ManagedAccount],
        routing: Pools,
        balanced: Bool,
        path: String,
        startTime: CFAbsoluteTime
    ) async {
        var ranked = AccountRotation.rankedHealthyAccounts(accounts, modelHint: resolvedModel)
        let agGroupKey = resolvedModel.lowercased().contains("claude") || resolvedModel.lowercased().contains("gpt") ? "3p" : "gemini"
        let agSessionKey = "ag|\(resolvedModel)|" + CodexTranslators.conversationKey(
            from: bodyObj,
            headers: originalHeaders,
            resolvedModel: resolvedModel
        )
        let preferredStickyId = lock.withLock { stickyAntigravityAccountByGroup[agGroupKey] }
        if !balanced, let stickyId = preferredStickyId,
                  let idx = ranked.firstIndex(where: { $0.id == stickyId }),
                  idx > 0 {
            let stickyAcc = ranked[idx]
            let topAcc = ranked[0]
            let sameTierBand = (stickyAcc.isPaidNonTrial == topAcc.isPaidNonTrial)
                && (stickyAcc.isTrialSubscription == topAcc.isTrialSubscription)
            let hasQuota = stickyAcc.quota == nil || stickyAcc.effectiveQuotaPercentage(forModelHint: resolvedModel) >= 5
            if sameTierBand && hasQuota {
                ranked.remove(at: idx)
                ranked.insert(stickyAcc, at: 0)
            }
        }
        guard !ranked.isEmpty else {
            let hasAnyHealthy = accounts.contains(where: \.isHealthyForUse)
            let allPaused = !accounts.isEmpty && accounts.allSatisfy(\.isDisabled)
            let msg: String
            if hasAnyHealthy {
                msg = "No enabled Antigravity accounts with access to \(requestedModel) (Trial/Free accounts do not support this model)"
            } else if allPaused {
                msg = "All Antigravity accounts are disabled — enable at least one in the Accounts tab"
            } else {
                msg = "No healthy enabled Antigravity accounts available"
            }
            await writeErrorJSON(to: client, status: 503, message: msg, isAnthropic: isAnthropic)
            emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: resolvedModel, route: "Antigravity Pool", status: 503, startTime: startTime, error: msg)
            return
        }

        var lastStatus = 502
        var lastErrorMsg = "All Antigravity accounts failed"
        var hasRecordedError = false

        func errorPriority(_ code: Int) -> Int {
            switch code {
            case 429: return 4
            case 500..<600: return 3
            case 401, 403: return 2
            case 404: return 1
            default: return 0
            }
        }

        func recordFailoverError(_ code: Int, _ msg: String) {
            if !hasRecordedError || errorPriority(code) >= errorPriority(lastStatus) {
                hasRecordedError = true
                lastStatus = code
                lastErrorMsg = msg
            }
        }

        // Up to 2 passes: pass 0 tries all eligible accounts; pass 1 retries accounts that hit burst 429 after a brief backoff.
        var passCandidates = ranked
        for pass in 0..<2 {
            var rateLimitedInPass: [ManagedAccount] = []
            while !passCandidates.isEmpty {
                if client.isClosed || Task.isCancelled { return }
                let selection = balanced ? routing.antigravity.acquire(
                    sessionKey: agSessionKey,
                    candidates: passCandidates.map { acc in
                        let rem = acc.quota == nil ? 100 : acc.effectiveQuotaPercentage(forModelHint: resolvedModel)
                        return .init(id: acc.id, tierBand: acc.isPaidNonTrial ? 3000 : (acc.isTrialSubscription ? 2000 : 1000),
                                     remainingPercent: rem, isHealthy: rem > 0, isPreferred: acc.id == preferredStickyId,
                                     sortKey: acc.email.lowercased())
                    }, retry: pass > 0 || passCandidates.count != ranked.count
                ) : nil
                var outcome = SessionAccountBalancer.Outcome.cancelled
                defer { routing.antigravity.finish(selection?.attempt, outcome) }
                let index = passCandidates.firstIndex { $0.id == selection?.id } ?? 0
                var account = passCandidates.remove(at: index)
                do {
                    if account.token.isExpiredOrExpiringSoon {
                        account = try await refreshGoogleAccountToken(account, force: false)
                    }
                } catch {
                    outcome = .failed
                    recordFailoverError(401, "Token refresh failed for \(account.email): \(error.localizedDescription)")
                    continue
                }

                let namespace = agSessionKey + "|" + account.id
                guard let envelope = try? ProxyTranslators.checkedAntigravityRequest(
                    body: bodyObj, isAnthropic: isAnthropic, resolvedModel: resolvedModel,
                    projectId: account.quota?.projectId, namespace: namespace
                ) else {
                    let message = "Tool schema exceeds the Gemini expansion limit"
                    await writeErrorJSON(to: client, status: 400, message: message, isAnthropic: isAnthropic)
                    emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: resolvedModel, route: account.email,
                            status: 400, startTime: startTime, isStream: isStream, error: message)
                    return
                }

                guard let payloadData = try? JSONSerialization.data(withJSONObject: envelope, options: [.sortedKeys, .withoutEscapingSlashes]) else {
                    await writeErrorJSON(to: client, status: 500, message: "Failed to encode upstream payload", isAnthropic: isAnthropic)
                    return
                }

                let endpoints = antigravityEndpoint.map { [$0] }
                    ?? (isStream ? Self.antigravityStreamEndpoints : Self.antigravityGenerateEndpoints)
                var shouldTryNextAccount = false
                var retried401 = false
                var endpointIdx = 0

                while endpointIdx < endpoints.count {
                    let endpoint = endpoints[endpointIdx]
                    if client.isClosed || Task.isCancelled { return }
                    guard isCurrent(account) else {
                        shouldTryNextAccount = true
                        break
                    }
                    var urlReq = URLRequest(url: endpoint)
                    urlReq.httpMethod = "POST"
                    urlReq.setValue("Bearer \(account.token.accessToken)", forHTTPHeaderField: "Authorization")
                    urlReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
                    urlReq.setValue(GoogleAPIClient.cliUserAgent, forHTTPHeaderField: "User-Agent")
                    urlReq.httpBody = payloadData

                    var sseHeadersSent = false
                    var usage = UsageTracker()
                    do {
                        let (statusCode, _, stream) = try await openUpstreamStream(for: urlReq, client: client, account: account)
                        defer { stream.delegate.cancel() }
                        if isStream {
                            let status = statusCode
                            if status == 401 {
                                let errBytes = await Self.collectErrorBody(from: stream, limit: 1024)
                                recordFailoverError(401, String(data: errBytes, encoding: .utf8) ?? "HTTP 401")
                                if !retried401 && !account.token.refreshToken.isEmpty {
                                    retried401 = true
                                    if let refreshed = try? await refreshGoogleAccountToken(account, force: true) {
                                        account = refreshed
                                        continue
                                    }
                                }
                                shouldTryNextAccount = true
                                break
                            }
                            if status == 429 || status == 403 || status == 404 {
                                let errBytes = await Self.collectErrorBody(from: stream, limit: 1024)
                                recordFailoverError(status, String(data: errBytes, encoding: .utf8) ?? "HTTP \(status)")
                                if status == 404 && endpointIdx + 1 < endpoints.count {
                                    endpointIdx += 1
                                    shouldTryNextAccount = true
                                    continue
                                }
                                if status == 429 {
                                    rateLimitedInPass.append(account)
                                }
                                shouldTryNextAccount = true
                                break
                            }
                            if status >= 500 {
                                let errBytes = await Self.collectErrorBody(from: stream, limit: 1024)
                                recordFailoverError(status, String(data: errBytes, encoding: .utf8) ?? "HTTP \(status)")
                                endpointIdx += 1
                                shouldTryNextAccount = true
                                continue
                            }
                            guard (200..<300).contains(status) else {
                                let errBytes = await Self.collectErrorBody(from: stream)
                                let errStr = String(data: errBytes, encoding: .utf8) ?? "HTTP \(status)"
                                await writeErrorJSON(to: client, status: status, message: errStr, isAnthropic: isAnthropic)
                                emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: resolvedModel, route: account.email, status: status, startTime: startTime, error: String(errStr.prefix(120)))
                                return
                            }

                            guard await writeSSEHeaders(to: client) else { throw CancellationError() }
                            sseHeadersSent = true
                            let anthropicConv = isAnthropic ? ProxyTranslators.AnthropicSSEConverter(requestedModel: requestedModel, namespace: namespace) : nil
                            let openAIConv = isAnthropic ? nil : ProxyTranslators.OpenAISSEConverter(requestedModel: requestedModel, namespace: namespace)
                            let action = try await Self.streamSSEPayloads(from: stream, client: client) { chunkData in
                                if chunkData == Data("[DONE]".utf8) { return .terminal }
                                usage.absorbJSON(chunkData, detectFirstToken: true)
                                let outEvents = isAnthropic
                                    ? (anthropicConv?.processAntigravityChunk(chunkData) ?? [])
                                    : (openAIConv?.processAntigravityChunk(chunkData) ?? [])
                                let chunkErr = anthropicConv?.failedErrorMessage ?? openAIConv?.failedErrorMessage
                                guard await self.deliverEvents(outEvents, to: client) else { return .downstreamClosed }
                                return chunkErr == nil ? .proceed : .upstreamError
                            }
                            let streamErr = anthropicConv?.failedErrorMessage ?? openAIConv?.failedErrorMessage
                            var delivered = action != .downstreamClosed
                            if delivered && streamErr == nil {
                                guard anthropicConv?.sawTerminal == true || openAIConv?.sawTerminal == true else { throw URLError(.badServerResponse) }
                                delivered = await deliverEvents(anthropicConv?.finish() ?? openAIConv?.finish() ?? [], to: client)
                            }
                            if delivered { delivered = await finishChunkedStream(to: client) }
                            if streamErr != nil { outcome = .failed }
                            else if delivered {
                                outcome = .succeeded
                                lock.withLock { if pools === routing { stickyAntigravityAccountByGroup[agGroupKey] = account.id } }
                            }
                            let finalStatus = !delivered ? 499 : (streamErr == nil ? 200 : (anthropicConv?.failedErrorCode ?? openAIConv?.failedErrorCode ?? 502))
                            let finalError = delivered ? streamErr.map { String($0.prefix(120)) } : "Client disconnected"
                            emitLog(
                                method: "POST",
                                path: path,
                                reqModel: requestedModel,
                                resModel: resolvedModel,
                                route: account.email,
                                status: finalStatus,
                                startTime: startTime,
                                usage: usage,
                                isStream: true,
                                error: finalError
                            )
                            return
                        } else {
                            var data = Data()
                            for try await chunk in stream.chunks {
                                try Task.checkCancellation()
                                data.append(chunk)
                                stream.delegate.consumed(chunk.count)
                            }
                            try Task.checkCancellation()
                            var status = statusCode
                            var embeddedMessage: String?
                            if (200..<300).contains(status) {
                                guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                                    throw URLError(.badServerResponse)
                                }
                                if let error = ProxyTranslators.upstreamError(root) {
                                    status = Self.antigravityErrorStatus(code: error.code, status: error.status)
                                    embeddedMessage = error.message
                                } else {
                                    usage.absorbDict(root)
                                    guard ProxyTranslators.antigravityTerminalReason(root) != nil else {
                                        await writeErrorJSON(to: client, status: 502, message: "Incomplete Antigravity response", isAnthropic: isAnthropic)
                                        emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: resolvedModel, route: account.email,
                                                status: 502, startTime: startTime, usage: usage, isStream: false, error: "Incomplete Antigravity response")
                                        return
                                    }
                                }
                            }
                            if status == 401 {
                                recordFailoverError(401, embeddedMessage ?? String(data: data, encoding: .utf8) ?? "HTTP 401")
                                if !retried401 && !account.token.refreshToken.isEmpty {
                                    retried401 = true
                                    if let refreshed = try? await refreshGoogleAccountToken(account, force: true) {
                                        account = refreshed
                                        continue
                                    }
                                }
                                shouldTryNextAccount = true
                                break
                            }
                            if status == 429 || status == 403 || status == 404 {
                                recordFailoverError(status, embeddedMessage ?? String(data: data, encoding: .utf8) ?? "HTTP \(status)")
                                if status == 404 && endpointIdx + 1 < endpoints.count {
                                    endpointIdx += 1
                                    shouldTryNextAccount = true
                                    continue
                                }
                                if status == 429 {
                                    rateLimitedInPass.append(account)
                                }
                                shouldTryNextAccount = true
                                break
                            }
                            if status >= 500 || status == 0 {
                                recordFailoverError(status == 0 ? 502 : status, embeddedMessage ?? String(data: data, encoding: .utf8) ?? "HTTP \(status)")
                                endpointIdx += 1
                                shouldTryNextAccount = true
                                continue
                            }
                            guard (200..<300).contains(status) else {
                                let errStr = embeddedMessage ?? String(data: data, encoding: .utf8) ?? "HTTP \(status)"
                                await writeErrorJSON(to: client, status: status, message: errStr, isAnthropic: isAnthropic)
                                emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: resolvedModel, route: account.email, status: status, startTime: startTime, error: String(errStr.prefix(120)))
                                return
                            }

                            let translated = isAnthropic
                                ? ProxyTranslators.antigravityToAnthropicResponse(data, requestedModel: requestedModel, namespace: namespace)
                                : ProxyTranslators.antigravityToOpenAIResponse(data, requestedModel: requestedModel, namespace: namespace)
                            let delivered = await writeJSONResponse(to: client, status: 200, body: translated)
                            if delivered {
                                outcome = .succeeded
                                lock.withLock { if pools === routing { stickyAntigravityAccountByGroup[agGroupKey] = account.id } }
                            }
                            emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: resolvedModel, route: account.email, status: delivered ? 200 : 499, startTime: startTime, usage: usage, isStream: false, error: delivered ? nil : "Client disconnected")
                            return
                        }
                    } catch {
                        if sseHeadersSent || client.isClosed || Task.isCancelled {
                            if sseHeadersSent { await writeSSEStreamError(to: client, message: error.localizedDescription, isAnthropic: isAnthropic) }
                            let closed = client.isClosed || Task.isCancelled
                            emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: resolvedModel, route: account.email, status: closed ? 499 : 502, startTime: startTime, usage: usage, isStream: isStream, error: closed ? "Client disconnected" : error.localizedDescription)
                            return
                        }
                        recordFailoverError(502, error.localizedDescription)
                        endpointIdx += 1
                        shouldTryNextAccount = true
                        continue
                    }
                }
                if !shouldTryNextAccount { break }
                outcome = .failed
            }

            // If every eligible account hit burst 429 on pass 0, wait briefly and retry once before surfacing 429.
            if pass == 0, !rateLimitedInPass.isEmpty, !client.isClosed, (CFAbsoluteTimeGetCurrent() - startTime) < 12.0 {
                try? await Task.sleep(nanoseconds: 1_200_000_000)
                passCandidates = rateLimitedInPass
            } else {
                break
            }
        }

        await writeErrorJSON(to: client, status: lastStatus, message: String(lastErrorMsg.prefix(400)), isAnthropic: isAnthropic)
        emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: resolvedModel, route: "Antigravity Pool", status: lastStatus, startTime: startTime, isStream: isStream, error: String(lastErrorMsg.prefix(120)))
    }

    // MARK: - Native Codex (ChatGPT Multi-Account Pool with Auto-Failover)

    private func beginTurn(_ key: TurnKey, routing: Pools) -> (UInt64, String?) {
        lock.withLock {
            turnSequence &+= 1
            guard pools.codex === routing.codex, let entry = codexTurnStates[key], entry.updatedAt.timeIntervalSinceNow > -1800 else {
                return (turnSequence, nil)
            }
            return (turnSequence, entry.token)
        }
    }

    private func storeCodexTurnState(_ token: String?, key: TurnKey, sequence: UInt64, routing: Pools) {
        let trimmed = token?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        guard !trimmed.isEmpty else { return }
        let now = Date()
        let cutoff = now.addingTimeInterval(-1800)
        lock.withLock {
            guard pools.codex === routing.codex, sequence > (codexTurnStates[key]?.sequence ?? 0) else { return }
            codexTurnStates[key] = (trimmed, now, sequence)
            if codexTurnStates.count > 256 {
                codexTurnStates = codexTurnStates.filter { $0.value.updatedAt >= cutoff }
                if codexTurnStates.count > 256 {
                    let sorted = codexTurnStates.sorted { $0.value.updatedAt > $1.value.updatedAt }
                    codexTurnStates = Dictionary(uniqueKeysWithValues: sorted.prefix(192).map { ($0.key, $0.value) })
                }
            }
        }
    }

    private func handleCodexRequest(
        client: AsyncClientConnection,
        bodyObj: [String: Any],
        originalHeaders: [String: String] = [:],
        requestedModel: String,
        resolvedModel: String,
        requestedEffort: String? = nil,
        isAnthropic: Bool,
        isStream: Bool,
        routing: Pools,
        balanced: Bool,
        path: String,
        startTime: CFAbsoluteTime
    ) async {
        let codexEffort = CodexTranslators.resolveReasoningEffort(requestedEffort, model: resolvedModel)
        let loggedModel = codexEffort.map { "\(resolvedModel) (\($0))" } ?? resolvedModel

        let db = codexStore.loadDatabase()
        let nowSec = Int64(Date().timeIntervalSince1970)
        var candidates = CodexAuthStore.rankAccounts(db.accounts, activeAccountId: db.activeAccountId, modelHint: resolvedModel, now: nowSec)
        guard !candidates.isEmpty else {
            let authenticated = db.accounts.contains { !$0.disabled && !$0.isAuthRevoked && !$0.auth.accessToken.isEmpty }
            let statusCode = authenticated ? 400 : 401
            let msg = authenticated
                ? "No enabled ChatGPT account in the pool supports '\(resolvedModel)' (Plus/Pro subscription required)"
                : CodexError.notAuthenticated.localizedDescription
            await writeErrorJSON(to: client, status: statusCode, message: msg, isAnthropic: isAnthropic)
            emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: loggedModel, route: "Native Codex", status: statusCode, startTime: startTime, error: msg)
            return
        }

        let promptCacheKey = CodexTranslators.derivePromptCacheKey(
            from: bodyObj,
            headers: originalHeaders,
            resolvedModel: resolvedModel
        )
        let sessionKey = CodexTranslators.conversationKey(from: bodyObj, headers: originalHeaders, resolvedModel: resolvedModel)
        let payloadObj = isAnthropic
            ? CodexTranslators.anthropicToCodexResponses(bodyObj, resolvedModel: resolvedModel, promptCacheKey: promptCacheKey)
            : CodexTranslators.openAIToCodexResponses(bodyObj, resolvedModel: resolvedModel, promptCacheKey: promptCacheKey)

        guard let payloadData = try? JSONSerialization.data(withJSONObject: payloadObj, options: [.sortedKeys, .withoutEscapingSlashes]) else {
            await writeErrorJSON(to: client, status: 500, message: "Failed to encode Codex payload", isAnthropic: isAnthropic)
            return
        }

        var lastStatus = 502
        var lastErrorMsg = "All Codex accounts failed"
        var lastRoute = "Native Codex"
        var rateLimitedFallback: (status: Int, message: String, route: String)? = nil

        let initialCount = candidates.count
        while !candidates.isEmpty {
            if client.isClosed || Task.isCancelled { return }
            let selection = balanced ? routing.codex.acquire(
                sessionKey: sessionKey,
                candidates: candidates.map { acc in
                    .init(id: acc.id, tierBand: acc.tierScore, remainingPercent: acc.effectiveRemainingPercent(now: nowSec),
                          isHealthy: acc.isHealthyForUse(now: nowSec), isPreferred: acc.id == db.activeAccountId,
                          sortKey: acc.displayEmail.lowercased())
                }, crossPaid: true, retry: candidates.count != initialCount
            ) : nil
            var outcome = SessionAccountBalancer.Outcome.cancelled
            defer { routing.codex.finish(selection?.attempt, outcome) }
            let index = candidates.firstIndex { $0.id == selection?.id } ?? 0
            let candidate = candidates.remove(at: index)
            let hasMoreCandidates = !candidates.isEmpty
            let turnKey = TurnKey(account: candidate.id, session: sessionKey)

            var auth: CodexAuthData
            do {
                auth = try await codexStore.proxyAuth(for: candidate, model: resolvedModel)
            } catch {
                lastStatus = 401
                lastErrorMsg = error.localizedDescription
                lastRoute = "Codex (\(candidate.displayEmail))"
                outcome = .failed
                onCodexAccountsChanged?()
                if hasMoreCandidates {
                    continue
                }
                break
            }

            for authAttempt in 0..<2 {
                if client.isClosed { return }
                var req = URLRequest(url: codexResponsesURL)
                req.httpMethod = "POST"
                req.setValue("Bearer \(auth.accessToken)", forHTTPHeaderField: "Authorization")
                req.setValue("application/json", forHTTPHeaderField: "Content-Type")
                req.setValue("text/event-stream", forHTTPHeaderField: "Accept")
                req.setValue("codex_cli_rs/0.177.3 (Mac OS 15.0; arm64)", forHTTPHeaderField: "User-Agent")
                req.setValue("codex_cli_rs", forHTTPHeaderField: "originator")
                req.setValue(promptCacheKey, forHTTPHeaderField: "session_id")
                let (turnNumber, priorState) = beginTurn(turnKey, routing: routing)
                if let turnState = priorState {
                    req.setValue(turnState, forHTTPHeaderField: "x-codex-turn-state")
                }
                if let acct = auth.accountId, !acct.isEmpty {
                    req.setValue(acct, forHTTPHeaderField: "chatgpt-account-id")
                }
                req.httpBody = payloadData

                let routeLabel = "Codex (\(auth.email ?? candidate.displayEmail))"
                var sseHeadersSent = false
                var usage = UsageTracker()
                var headerQuota: CodexQuotaSnapshot?
                do {
                    let (status, respHeaders, stream) = try await openUpstreamStream(for: req, client: client)
                    defer { stream.delegate.cancel() }
                    // Merge partial headers under the store lock, not against the pre-request snapshot.
                    headerQuota = CodexAuthStore.parseRateLimitHeaders(respHeaders, existing: nil)

                    if status == 401 {
                        let initialErrData = await Self.collectErrorBody(from: stream)
                        let errStr = String(data: initialErrData, encoding: .utf8) ?? "Codex HTTP 401"
                        var transientRefreshFailure = false
                        if authAttempt == 0 && !auth.refreshToken.isEmpty {
                            do {
                                auth = try await codexStore.proxyAuth(for: candidate, model: resolvedModel, failedAccessToken: auth.accessToken)
                                onCodexAccountsChanged?()
                                continue
                            } catch {
                                let lowerRef = error.localizedDescription.lowercased()
                                let isPermanentRefreshErr = lowerRef.contains("invalid_grant")
                                    || lowerRef.contains("token_revoked")
                                    || lowerRef.contains("refresh_token_reused")
                                    || lowerRef.contains("account_deactivated")
                                if !isPermanentRefreshErr {
                                    transientRefreshFailure = true
                                }
                            }
                        }
                        outcome = .failed
                        if !transientRefreshFailure {
                            codexStore.recordAuthError(accountId: candidate.id, error: "HTTP 401: " + errStr, expectedAccessToken: auth.accessToken)
                        }
                        onCodexAccountsChanged?()
                        lastStatus = 401
                        lastErrorMsg = errStr
                        lastRoute = routeLabel
                        if hasMoreCandidates {
                            break // Fail over to next ChatGPT account
                        }
                        await writeErrorJSON(to: client, status: 401, message: String(errStr.prefix(400)), isAnthropic: isAnthropic)
                        emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: loggedModel, route: routeLabel, status: 401, startTime: startTime, error: String(errStr.prefix(120)))
                        return
                    }

                    if status == 429 || status == 402 || status == 403 {
                        let errData = await Self.collectErrorBody(from: stream)
                        let errStr = String(data: errData, encoding: .utf8) ?? "Codex HTTP \(status)"
                        if CodexAuthStore.isPermanentAccountError(status: status, body: errData, headers: respHeaders) {
                            outcome = .failed
                            codexStore.recordAuthError(accountId: candidate.id, error: "HTTP 403 (account_deactivated): " + errStr, expectedAccessToken: auth.accessToken)
                            onCodexAccountsChanged?()
                            lastStatus = 403
                            lastErrorMsg = errStr
                            lastRoute = routeLabel
                            if hasMoreCandidates {
                                break // Fail over away from deactivated/revoked account
                            }
                            await writeErrorJSON(to: client, status: 403, message: String(errStr.prefix(400)), isAnthropic: isAnthropic)
                            emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: loggedModel, route: routeLabel, status: 403, startTime: startTime, error: String(errStr.prefix(120)))
                            return
                        }
                        guard CodexAuthStore.isUsageLimit(status: status, body: errData, headers: respHeaders) else {
                            // WAF challenges and transient throttles are not evidence of account exhaustion.
                            let message = errStr.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("<")
                                ? "Codex HTTP \(status) (upstream HTML response)" : String(errStr.prefix(400))
                            await writeErrorJSON(to: client, status: status, message: message, isAnthropic: isAnthropic)
                            emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: loggedModel, route: routeLabel, status: status, startTime: startTime, error: String(message.prefix(120)))
                            return
                        }
                        outcome = .failed
                        let resetAt = CodexAuthStore.parseRateLimitErrorResetAt(body: errData, headers: respHeaders)
                        codexStore.recordRateLimit(
                            accountId: candidate.id,
                            resetAt: resetAt,
                            error: errStr,
                            quotaUpdate: headerQuota
                        )
                        onCodexAccountsChanged?()
                        // Refresh exact 5h/7d windows in background for real endpoints
                        if codexResponsesURL == CodexAuthStore.responsesEndpoint {
                            let storeRef = codexStore
                            let cid = candidate.id
                            let cb = onCodexAccountsChanged
                            Task.detached(priority: .utility) {
                                _ = try? await storeRef.fetchUsage(forAccountId: cid, preserveCooldown: true)
                                cb?()
                            }
                        }
                        lastStatus = status
                        lastErrorMsg = errStr
                        lastRoute = routeLabel
                        if status == 429 && rateLimitedFallback == nil {
                            rateLimitedFallback = (status, errStr, routeLabel)
                        }
                        if hasMoreCandidates {
                            emitLog(
                                method: "POST",
                                path: path,
                                reqModel: requestedModel,
                                resModel: loggedModel,
                                route: routeLabel,
                                status: status,
                                startTime: startTime,
                                error: "Limit reached — rotating to next ChatGPT account"
                            )
                            break // Seamless failover to next ChatGPT account on the same request
                        }
                        await writeErrorJSON(to: client, status: status, message: String(errStr.prefix(400)), isAnthropic: isAnthropic)
                        emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: loggedModel, route: routeLabel, status: status, startTime: startTime, error: String(errStr.prefix(120)))
                        return
                    }

                    if !(200..<300).contains(status) {
                        let errData = await Self.collectErrorBody(from: stream)
                        let errStr = String(data: errData, encoding: .utf8) ?? "Codex HTTP \(status)"
                        if let headerQuota {
                            codexStore.updateQuota(accountId: candidate.id, quota: headerQuota, preserveCooldown: true)
                            onCodexAccountsChanged?()
                        }
                        let lowerErr = errStr.lowercased()
                        let isUnsupportedModel = (status == 400 || status == 404) && (
                            lowerErr.contains("model_not_in_accessible_catalog")
                            || lowerErr.contains("model_not_found")
                            || lowerErr.contains("is not supported when using codex")
                        )
                        if isUnsupportedModel {
                            outcome = .failed
                            codexStore.recordUnsupportedModel(accountId: candidate.id, model: resolvedModel)
                            onCodexAccountsChanged?()
                            if hasMoreCandidates {
                                emitLog(
                                    method: "POST",
                                    path: path,
                                    reqModel: requestedModel,
                                    resModel: loggedModel,
                                    route: routeLabel,
                                    status: status,
                                    startTime: startTime,
                                    error: "Model unsupported on account — trying next ChatGPT account"
                                )
                                break
                            }
                            if let rl = rateLimitedFallback {
                                await writeErrorJSON(to: client, status: rl.status, message: String(rl.message.prefix(400)), isAnthropic: isAnthropic)
                                emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: loggedModel, route: rl.route, status: rl.status, startTime: startTime, error: String(rl.message.prefix(120)))
                                return
                            }
                        }
                        lastStatus = status
                        lastErrorMsg = errStr
                        lastRoute = routeLabel
                        if status >= 500 && hasMoreCandidates {
                            break // Fail over on 5xx upstream error
                        }
                        await writeErrorJSON(to: client, status: status, message: String(errStr.prefix(400)), isAnthropic: isAnthropic)
                        emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: loggedModel, route: routeLabel, status: status, startTime: startTime, error: String(errStr.prefix(120)))
                        return
                    }

                    func isCodexStreamUsageLimit(code: String?, message: String) -> Bool {
                        let c = (code ?? "").lowercased()
                        let m = message.lowercased()
                        return ["usage_limit_reached", "usage_limit_exceeded", "insufficient_quota", "quota_exceeded"].contains(c)
                            || m.contains("usage_limit_reached") || m.contains("quota_exceeded")
                    }

                    if isStream {
                        guard await writeSSEHeaders(to: client) else { throw CancellationError() }
                        sseHeadersSent = true
                    }
                    let aConv = isStream && isAnthropic ? CodexTranslators.CodexToAnthropicSSEConverter(requestedModel: requestedModel) : nil
                    let oConv = isStream && !isAnthropic ? CodexTranslators.CodexToOpenAISSEConverter(requestedModel: requestedModel) : nil
                    let agg = isStream ? nil : CodexTranslators.CodexResponseAggregator()
                    let action = try await Self.streamSSEPayloads(from: stream, client: client) { data in
                        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any] else {
                            throw URLError(.cannotParseResponse)
                        }
                        usage.absorbDict(root, detectFirstToken: true)
                        agg?.processEvent(data)
                        let events = aConv?.processEvent(data) ?? oConv?.processEvent(data) ?? []
                        guard await self.deliverEvents(events, to: client) else { return .downstreamClosed }
                        if (agg?.failedErrorMessage ?? aConv?.failedErrorMessage ?? oConv?.failedErrorMessage) != nil { return .upstreamError }
                        return usage.sawCodexTerminal ? .terminal : .proceed
                    }
                    stream.delegate.cancel()
                    guard action != .proceed else { throw URLError(.badServerResponse) }
                    let failure = agg?.failedErrorMessage ?? aConv?.failedErrorMessage ?? oConv?.failedErrorMessage
                    let code = agg?.failedErrorCode ?? aConv?.failedErrorCode ?? oConv?.failedErrorCode
                    let limited = failure.map { isCodexStreamUsageLimit(code: code, message: $0) } ?? false
                    var delivered = action != .downstreamClosed
                    if let failure, limited {
                        outcome = .failed
                        let body = agg?.failureBody ?? aConv?.failureBody ?? oConv?.failureBody ?? Data()
                        let reset = CodexAuthStore.parseRateLimitErrorResetAt(body: body, headers: respHeaders)
                        codexStore.recordRateLimit(accountId: candidate.id, resetAt: reset, error: failure, quotaUpdate: headerQuota)
                    } else if usage.sawCodexTerminal {
                        codexStore.recordSuccess(accountId: candidate.id, quotaUpdate: headerQuota)
                    } else if let headerQuota {
                        codexStore.updateQuota(accountId: candidate.id, quota: headerQuota, preserveCooldown: true)
                    }
                    onCodexAccountsChanged?()
                    let statusCode = limited ? 429 : (failure == nil ? 200 : 502)
                    if let failure, !isStream, delivered {
                        if limited && !usage.generationStarted && (usage.outputTokens ?? 0) == 0 && hasMoreCandidates && !Task.isCancelled {
                            rateLimitedFallback = rateLimitedFallback ?? (429, failure, routeLabel)
                            break
                        }
                        delivered = await writeErrorJSON(to: client, status: statusCode, message: String(failure.prefix(400)), isAnthropic: isAnthropic)
                    } else if action == .terminal {
                        if let agg {
                            let data = isAnthropic ? agg.buildAnthropicJSON(requestedModel: requestedModel) : agg.buildOpenAIJSON(requestedModel: requestedModel)
                            delivered = await writeJSONResponse(to: client, status: 200, body: data)
                        } else {
                            delivered = await deliverEvents(aConv?.finish() ?? oConv?.finish() ?? [], to: client)
                        }
                    }
                    if delivered && isStream { delivered = await finishChunkedStream(to: client) }
                    if delivered && action == .terminal {
                        outcome = .succeeded
                        storeCodexTurnState(respHeaders["x-codex-turn-state"], key: turnKey, sequence: turnNumber, routing: routing)
                    }
                    emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: loggedModel, route: routeLabel,
                            status: delivered ? statusCode : 499, startTime: startTime, usage: usage, isStream: isStream,
                            error: delivered ? failure.map { String($0.prefix(120)) } : "Client disconnected")
                    return
                } catch {
                    if let headerQuota {
                        codexStore.updateQuota(accountId: candidate.id, quota: headerQuota, preserveCooldown: true)
                        onCodexAccountsChanged?()
                    }
                    let cancelled = Task.isCancelled || client.isClosed || error is CancellationError || (error as? URLError)?.code == .cancelled
                    if !cancelled && !sseHeadersSent && !usage.generationStarted && (usage.outputTokens ?? 0) == 0 && hasMoreCandidates {
                        lastStatus = 502
                        lastErrorMsg = error.localizedDescription
                        lastRoute = routeLabel
                        break
                    }
                    if sseHeadersSent {
                        await writeSSEStreamError(to: client, message: error.localizedDescription, isAnthropic: isAnthropic)
                    } else if !client.isClosed {
                        await writeErrorJSON(to: client, status: 502, message: error.localizedDescription, isAnthropic: isAnthropic)
                    }
                    let closed = client.isClosed || Task.isCancelled
                    emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: loggedModel, route: routeLabel,
                            status: closed ? 499 : 502, startTime: startTime, usage: usage, isStream: isStream,
                            error: closed ? "Client disconnected" : error.localizedDescription)
                    return
                }
            }
            outcome = .failed
        }

        await writeErrorJSON(to: client, status: lastStatus, message: String(lastErrorMsg.prefix(400)), isAnthropic: isAnthropic)
        emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: loggedModel, route: lastRoute, status: lastStatus, startTime: startTime, isStream: isStream, error: String(lastErrorMsg.prefix(120)))
    }

    // MARK: - Custom Provider Forwarding (Same-Protocol Passthrough + Cross-Protocol Translation)

    private func handleCustomProviderRequest(
        client: AsyncClientConnection,
        provider: CustomAPIProvider,
        originalBodyObj: [String: Any],
        originalHeaders: [String: String],
        requestedModel: String,
        mappedModel: String,
        requestedEffort: String? = nil,
        isAnthropic: Bool,
        isStream: Bool,
        path: String,
        rawPath: String = "",
        startTime: CFAbsoluteTime
    ) async {
        if client.isClosed || Task.isCancelled { return }
        let clientProtocol: ProviderProtocol = isAnthropic ? .anthropic : .openai
        let upstreamIsAnthropic = (provider.protocolKind == .anthropic)
        let needsCrossTranslation = (clientProtocol != provider.protocolKind)

        let querySuffix: String
        if let qIdx = rawPath.firstIndex(of: "?"), upstreamIsAnthropic && !needsCrossTranslation {
            querySuffix = String(rawPath[qIdx...])
        } else {
            querySuffix = ""
        }

        let targetURLStr: String
        let base = provider.normalizedBaseURL
        if upstreamIsAnthropic {
            targetURLStr = (base.hasSuffix("/v1") ? "\(base)/messages" : "\(base)/v1/messages") + querySuffix
        } else {
            targetURLStr = base.hasSuffix("/v1") ? "\(base)/chat/completions" : "\(base)/v1/chat/completions"
        }
        guard provider.isValidBaseURL, let targetURL = URL(string: targetURLStr) else {
            await writeErrorJSON(to: client, status: 500, message: "Invalid provider base URL", isAnthropic: isAnthropic)
            return
        }

        let effectiveModel = mappedModel.isEmpty ? provider.defaultModel : mappedModel
        let loggedModel = requestedEffort.map { "\(effectiveModel) (\($0))" } ?? effectiveModel
        let forwardBody: [String: Any]
        if !needsCrossTranslation {
            var copy = isAnthropic
                ? ProxyTranslators.sanitizeAnthropicHistoryForPassthrough(originalBodyObj)
                : originalBodyObj
            if !effectiveModel.isEmpty { copy["model"] = effectiveModel }
            if !upstreamIsAnthropic && isStream && copy["stream_options"] == nil {
                copy["stream_options"] = ["include_usage": true]
            }
            forwardBody = copy
        } else if isAnthropic && !upstreamIsAnthropic {
            forwardBody = ProxyTranslators.anthropicRequestToOpenAI(
                originalBodyObj,
                model: effectiveModel.isEmpty ? provider.defaultModel : effectiveModel,
                stream: isStream
            )
        } else {
            forwardBody = ProxyTranslators.openAIRequestToAnthropic(
                originalBodyObj,
                model: effectiveModel.isEmpty ? provider.defaultModel : effectiveModel,
                stream: isStream
            )
        }

        guard let payloadData = try? JSONSerialization.data(withJSONObject: forwardBody, options: [.sortedKeys, .withoutEscapingSlashes]) else {
            await writeErrorJSON(to: client, status: 500, message: "Failed to encode body", isAnthropic: isAnthropic)
            return
        }

        var req = URLRequest(url: targetURL)
        req.httpMethod = "POST"
        req.setValue("application/json", forHTTPHeaderField: "Content-Type")
        provider.applyAuthHeaders(to: &req, anthropicVersion: originalHeaders["anthropic-version"] ?? "2023-06-01")
        if upstreamIsAnthropic, let beta = originalHeaders["anthropic-beta"] {
            req.setValue(beta, forHTTPHeaderField: "anthropic-beta")
        }
        req.httpBody = payloadData

        var sseHeadersSent = false
        var usage = UsageTracker()
        do {
            if isStream {
                let (status, _, stream) = try await openUpstreamStream(for: req, client: client)
                defer { stream.delegate.cancel() }
                if !(200..<300).contains(status) {
                    let errData = await Self.collectErrorBody(from: stream)
                    let errStr = GoogleAPIClient.sanitizeHTTPErrorBody(errData, status: status)
                    let isValidJSON = !errData.isEmpty && (try? JSONSerialization.jsonObject(with: errData)) != nil
                    if needsCrossTranslation || !isValidJSON {
                        await writeErrorJSON(to: client, status: status, message: errStr, isAnthropic: isAnthropic)
                    } else {
                        await writeJSONResponse(to: client, status: status, body: errData)
                    }
                    emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: loggedModel, route: provider.name, status: status, startTime: startTime, error: String(errStr.prefix(120)))
                    return
                }
                guard await writeSSEHeaders(to: client) else { throw CancellationError() }
                sseHeadersSent = true
                var completed = true
                var crossStreamErr: String? = nil

                if !needsCrossTranslation {
                    // Buffered chunk passthrough with immediate client-disconnect cancellation + SSE usage telemetry
                    var parser = SSEParser()
                    for try await chunk in stream.chunks {
                        defer { stream.delegate.consumed(chunk.count) }
                        if client.isClosed || Task.isCancelled {
                            completed = false
                            break
                        }
                        var cursor = chunk.startIndex
                        while let data = try parser.next(in: chunk, cursor: &cursor) {
                            usage.absorbJSON(data, detectFirstToken: true)
                        }
                        // Never insert a disconnect probe into a split upstream event.
                        if !(await writeChunkedData(to: client, data: chunk, atEventBoundary: parser.atEventBoundary)) {
                            completed = false
                            break
                        }
                    }
                    if let data = try parser.finish() { usage.absorbJSON(data, detectFirstToken: true) }
                    if Task.isCancelled { completed = false }
                } else {
                    let model = requestedModel.isEmpty ? effectiveModel : requestedModel
                    let toAnthropic = isAnthropic ? ProxyTranslators.OpenAIToAnthropicSSEConverter(requestedModel: model) : nil
                    let toOpenAI = isAnthropic ? nil : ProxyTranslators.AnthropicToOpenAISSEConverter(requestedModel: model)
                    let action = try await Self.streamSSEPayloads(from: stream, client: client) { data in
                        usage.absorbJSON(data, detectFirstToken: true)
                        let events = toAnthropic?.processOpenAIChunk(data) ?? toOpenAI?.processAnthropicChunk(data) ?? []
                        if (toAnthropic?.failedErrorMessage ?? toOpenAI?.failedErrorMessage) != nil && events.isEmpty {
                            throw URLError(.cannotParseResponse)
                        }
                        guard await self.deliverEvents(events, to: client) else { return .downstreamClosed }
                        if (toAnthropic?.failedErrorMessage ?? toOpenAI?.failedErrorMessage) != nil { return .upstreamError }
                        // OpenAI can send usage after finish_reason but before [DONE].
                        return toOpenAI?.sawTerminal == true || data == Data("[DONE]".utf8) ? .terminal : .proceed
                    }
                    completed = action != .downstreamClosed
                    crossStreamErr = toAnthropic?.failedErrorMessage ?? toOpenAI?.failedErrorMessage
                    if completed && crossStreamErr == nil {
                        guard toAnthropic?.sawTerminal == true || toOpenAI?.sawTerminal == true else { throw URLError(.badServerResponse) }
                        completed = await deliverEvents(toAnthropic?.finish() ?? toOpenAI?.finish() ?? [], to: client)
                    }
                }

                if completed { completed = await finishChunkedStream(to: client) }
                let finalStatus = !completed ? 499 : (crossStreamErr != nil ? 502 : status)
                let finalError = completed ? crossStreamErr.map { String($0.prefix(120)) } : "Client disconnected"
                emitLog(
                    method: "POST",
                    path: path,
                    reqModel: requestedModel,
                    resModel: loggedModel,
                    route: provider.name,
                    status: finalStatus,
                    startTime: startTime,
                    usage: usage,
                    isStream: true,
                    error: finalError
                )
            } else {
                let (data, resp) = try await Self.upstreamSession.data(for: req)
                let status = (resp as? HTTPURLResponse)?.statusCode ?? 502
                if !(200..<300).contains(status) {
                    let errStr = GoogleAPIClient.sanitizeHTTPErrorBody(data, status: status)
                    let isValidJSON = !data.isEmpty && (try? JSONSerialization.jsonObject(with: data)) != nil
                    if needsCrossTranslation || !isValidJSON {
                        await writeErrorJSON(to: client, status: status, message: errStr, isAnthropic: isAnthropic)
                    } else {
                        await writeJSONResponse(to: client, status: status, body: data)
                    }
                    emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: loggedModel, route: provider.name, status: status, startTime: startTime, error: String(errStr.prefix(120)))
                    return
                }
                usage.absorbJSON(data)
                let outData: Data
                if !needsCrossTranslation {
                    outData = data
                } else if isAnthropic && !upstreamIsAnthropic {
                    outData = ProxyTranslators.openAIResponseToAnthropic(data, requestedModel: requestedModel.isEmpty ? effectiveModel : requestedModel)
                } else {
                    outData = ProxyTranslators.anthropicResponseToOpenAI(data, requestedModel: requestedModel.isEmpty ? effectiveModel : requestedModel)
                }
                let delivered = await writeJSONResponse(to: client, status: status, body: outData)
                emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: loggedModel, route: provider.name, status: delivered ? status : 499, startTime: startTime, usage: usage, isStream: false, error: delivered ? nil : "Client disconnected")
            }
        } catch {
            if sseHeadersSent {
                await writeSSEStreamError(to: client, message: error.localizedDescription, isAnthropic: isAnthropic)
            } else {
                await writeErrorJSON(to: client, status: 502, message: error.localizedDescription, isAnthropic: isAnthropic)
            }
            let closed = client.isClosed || Task.isCancelled
            emitLog(method: "POST", path: path, reqModel: requestedModel, resModel: loggedModel, route: provider.name, status: closed ? 499 : 502, startTime: startTime, usage: usage, isStream: isStream, error: closed ? "Client disconnected" : error.localizedDescription)
        }
    }

    private func isCurrent(_ account: ManagedAccount) -> Bool {
        lock.withLock {
            currentAccounts.contains { $0.id == account.id && $0.email == account.email && $0.isHealthyForUse && $0.token == account.token }
        }
    }

    private func emitLog(
        method: String,
        path: String,
        reqModel: String,
        resModel: String,
        route: String,
        status: Int,
        startTime: CFAbsoluteTime,
        usage: UsageTracker? = nil,
        isStream: Bool? = nil,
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
            ttftMs: usage?.ttftMs(from: startTime),
            inputTokens: usage?.inputTokens,
            outputTokens: usage?.outputTokens,
            cacheReadTokens: usage?.cacheReadTokens,
            cacheWriteTokens: usage?.cacheWriteTokens,
            reasoningTokens: usage?.reasoningTokens,
            isStream: isStream,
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

    // MARK: - Low-Level HTTP Framing (strict Content-Length & bounded Chunked decoding)

    private func readHTTPRequest(from client: AsyncClientConnection) async -> HTTPRequest? {
        var buffer = Data()
        let delimiter = Data([0x0D, 0x0A, 0x0D, 0x0A]) // \r\n\r\n
        var headerEndRange: Range<Data.Index>? = nil

        while headerEndRange == nil {
            guard let chunk = await client.readChunk(timeoutSeconds: 30) else { return nil }
            buffer.append(chunk)
            headerEndRange = buffer.range(of: delimiter)
            if buffer.count > 262_144 && headerEndRange == nil { return nil } // 256 KB max headers
        }

        guard let range = headerEndRange, range.upperBound <= 262_144 else { return nil }
        let headerData = buffer[..<range.lowerBound]
        var bodyData = Data(buffer[range.upperBound...])

        guard let headerStr = String(data: headerData, encoding: .utf8) else { return nil }
        let lines = headerStr.components(separatedBy: "\r\n")
        guard let requestLine = lines.first, !requestLine.contains("\r"), !requestLine.contains("\n") else { return nil }
        let reqParts = requestLine.split(separator: " ", maxSplits: 2)
        guard reqParts.count >= 2 else { return nil }

        let method = String(reqParts[0]).uppercased()
        let path = String(reqParts[1])
        var headers: [String: String] = [:]
        let ows = CharacterSet(charactersIn: " \t")
        for line in lines.dropFirst() {
            guard !line.contains("\r"), !line.contains("\n"),
                  let colon = line.firstIndex(of: ":"), colon != line.startIndex,
                  line[..<colon].allSatisfy({ $0.isASCII && ($0.isLetter || $0.isNumber || "!#$%&'*+-.^_`|~".contains($0)) }) else { return nil }
            let k = line[..<colon].lowercased()
            let v = line[line.index(after: colon)...].trimmingCharacters(in: ows)
            if let existing = headers[k] {
                if k == "content-length" {
                    guard existing == v else { return nil }
                } else {
                    headers[k] = "\(existing), \(v)"
                }
            } else {
                headers[k] = v
            }
        }

        let maxBodyBytes = 32 * 1024 * 1024
        var contentLength = 0
        if let te = headers["transfer-encoding"] {
            let codings = te.lowercased().components(separatedBy: ",").map { $0.trimmingCharacters(in: ows) }
            guard headers["content-length"] == nil, codings == ["chunked"] else { return nil }
        } else if let value = headers["content-length"] {
            guard value.utf8.allSatisfy({ (48...57).contains($0) }),
                  let length = Int(value), length <= maxBodyBytes else { return nil }
            contentLength = length
        }

        if let expect = headers["expect"]?.lowercased(), expect.contains("100-continue") {
            guard await client.sendAll(Data("HTTP/1.1 100 Continue\r\n\r\n".utf8), interim: true) else {
                return nil
            }
        }

        if headers["transfer-encoding"] != nil {
            guard let decoded = await readChunkedBody(from: client, initial: bodyData, maxBytes: maxBodyBytes) else {
                return nil
            }
            return HTTPRequest(method: method, path: path, headers: headers, body: decoded)
        }

        while bodyData.count < contentLength {
            guard let chunk = await client.readChunk(timeoutSeconds: 120) else { return nil }
            bodyData.append(chunk)
        }
        return HTTPRequest(method: method, path: path, headers: headers, body: Data(bodyData.prefix(contentLength)))
    }

    private func readChunkedBody(from client: AsyncClientConnection, initial: Data, maxBytes: Int) async -> Data? {
        var raw = initial
        var out = Data()
        let crlf = Data([0x0D, 0x0A])
        let maxSizeLineBytes = 1024
        let maxTrailerBytes = 8192

        func ensureBytes(_ minCount: Int) async -> Bool {
            while raw.count < minCount {
                guard let chunk = await client.readChunk(timeoutSeconds: 120) else { return false }
                raw.append(chunk)
                if raw.count > maxBytes + maxSizeLineBytes { return false }
            }
            return true
        }

        while true {
            while raw.range(of: crlf) == nil {
                if raw.count > maxSizeLineBytes { return nil }
                guard let chunk = await client.readChunk(timeoutSeconds: 120) else { return nil }
                raw.append(chunk)
                if raw.count > maxBytes + maxSizeLineBytes { return nil }
            }
            guard let lineRange = raw.range(of: crlf) else { return nil }
            let sizeLineLen = raw.distance(from: raw.startIndex, to: lineRange.lowerBound)
            guard sizeLineLen <= maxSizeLineBytes else { return nil }
            guard let line = String(data: raw[..<lineRange.lowerBound], encoding: .utf8),
                  !line.contains("\r"), !line.contains("\n") else { return nil }
            let size = line.prefix { $0 != ";" }
            guard size.allSatisfy({ $0.isASCII && $0.isHexDigit }),
                  let chunkSize = Int(size, radix: 16) else { return nil }
            raw.removeSubrange(..<lineRange.upperBound)
            if chunkSize == 0 {
                // Drain optional trailer header lines + terminating empty CRLF
                var trailerConsumed = 0
                while true {
                    if let tRange = raw.range(of: crlf) {
                        let lineLen = raw.distance(from: raw.startIndex, to: tRange.lowerBound)
                        trailerConsumed += lineLen + 2
                        raw.removeSubrange(..<tRange.upperBound)
                        if lineLen == 0 {
                            return out
                        }
                        if trailerConsumed > maxTrailerBytes { return nil }
                    } else {
                        if trailerConsumed + raw.count > maxTrailerBytes { return nil }
                        guard let chunk = await client.readChunk(timeoutSeconds: 5) else { return nil }
                        raw.append(chunk)
                    }
                }
            }
            guard chunkSize <= maxBytes - out.count else { return nil }
            guard await ensureBytes(chunkSize + 2) else { return nil }
            // Verify chunk ends with CRLF
            let trailStart = raw.index(raw.startIndex, offsetBy: chunkSize)
            let trailEnd = raw.index(trailStart, offsetBy: 2)
            guard raw[trailStart..<trailEnd] == crlf else { return nil }

            out.append(raw[raw.startIndex..<trailStart])
            raw.removeSubrange(..<trailEnd)
        }
    }

    @discardableResult
    private func writeJSONResponse(to client: AsyncClientConnection, status: Int, body: Data) async -> Bool {
        await writeRawResponse(
            to: client,
            status: status,
            statusText: httpStatusText(status),
            headers: [
                "Content-Type": "application/json; charset=utf-8"
            ],
            body: body
        )
    }

    @discardableResult
    private func writeErrorJSON(to client: AsyncClientConnection, status: Int, message: String, isAnthropic: Bool) async -> Bool {
        let status = (400..<600).contains(status) ? status : 502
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
        return await writeJSONResponse(to: client, status: status, body: data)
    }

    @discardableResult
    private func writeRawResponse(
        to client: AsyncClientConnection,
        status: Int,
        statusText: String,
        headers: [String: String],
        body: Data
    ) async -> Bool {
        var head = "HTTP/1.1 \(status) \(statusText)\r\n"
        for (k, v) in headers {
            head += "\(k): \(v)\r\n"
        }
        let forbidBody = (status == 204 || status == 304 || (100..<200).contains(status))
        if !forbidBody {
            head += "Content-Length: \(body.count)\r\n"
        }
        head += "Connection: close\r\n\r\n"
        var payload = Data(head.utf8)
        if !forbidBody && !body.isEmpty {
            payload.append(body)
        }
        return await client.sendAll(payload)
    }

    private func writeSSEHeaders(to client: AsyncClientConnection) async -> Bool {
        let head = "HTTP/1.1 200 OK\r\nContent-Type: text/event-stream; charset=utf-8\r\nCache-Control: no-cache\r\nTransfer-Encoding: chunked\r\nConnection: close\r\n\r\n"
        return await client.sendAll(Data(head.utf8), startsSSE: true)
    }

    private func deliverEvents(_ events: [String], to client: AsyncClientConnection) async -> Bool {
        for event in events {
            guard await writeChunkedData(to: client, data: Data(event.utf8)) else { return false }
        }
        return !client.isClosed
    }

    private func writeChunkedData(to client: AsyncClientConnection, data: Data, atEventBoundary: Bool? = nil) async -> Bool {
        guard !data.isEmpty else { return !client.isClosed }
        let hex = String(data.count, radix: 16)
        var frame = Data("\(hex)\r\n".utf8)
        frame.append(data)
        frame.append(Data("\r\n".utf8))
        return await client.sendAll(frame, atEventBoundary: atEventBoundary)
    }

    @discardableResult
    private func finishChunkedStream(to client: AsyncClientConnection) async -> Bool {
        await client.sendAll(Data("0\r\n\r\n".utf8), finishes: true)
    }

    static func estimateTokensExcludingBase64(_ body: Data) -> Int {
        guard let obj = try? JSONSerialization.jsonObject(with: body) else {
            return max(1, body.count / 4)
        }
        var textBytes = 0
        var imageCount = 0
        func walk(_ node: Any, key: String?) {
            if let s = node as? String {
                if (key == "data" && s.count > 256) || s.lowercased().hasPrefix("data:image/") {
                    imageCount += 1
                } else {
                    textBytes += s.utf8.count
                }
            } else if let dict = node as? [String: Any] {
                for (k, v) in dict { walk(v, key: k) }
            } else if let arr = node as? [Any] {
                for v in arr { walk(v, key: nil) }
            }
        }
        walk(obj, key: nil)
        return max(1, (textBytes / 4) + (imageCount * 256))
    }

    /// Emits a valid protocol-level SSE error event inside an already-started chunked SSE stream
    /// (never writes raw HTTP status headers inside a chunked body, preventing InvalidHTTPResponse).
    private func writeSSEStreamError(to client: AsyncClientConnection, message: String, isAnthropic: Bool) async {
        guard !client.isClosed else { return }
        let eventStr: String
        if isAnthropic {
            let obj: [String: Any] = [
                "type": "error",
                "error": [
                    "type": "api_error",
                    "message": "Upstream stream interrupted: \(message)"
                ]
            ]
            let json = (try? JSONSerialization.data(withJSONObject: obj)).flatMap { String(data: $0, encoding: .utf8) }
                ?? "{\"type\":\"error\",\"error\":{\"type\":\"api_error\",\"message\":\"Upstream stream interrupted\"}}"
            eventStr = "event: error\ndata: \(json)\n\n"
        } else {
            let obj: [String: Any] = [
                "error": [
                    "message": "Upstream stream interrupted: \(message)",
                    "type": "proxy_error"
                ]
            ]
            let json = (try? JSONSerialization.data(withJSONObject: obj)).flatMap { String(data: $0, encoding: .utf8) }
                ?? "{\"error\":{\"message\":\"Upstream stream interrupted\"}}"
            eventStr = "data: \(json)\n\ndata: [DONE]\n\n"
        }
        _ = await writeChunkedData(to: client, data: Data(eventStr.utf8))
        await finishChunkedStream(to: client)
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
        case 504: return "Gateway Timeout"
        default: return "HTTP \(code)"
        }
    }
}
