import Darwin
import Foundation
import OpenAGCore

@_silgen_name("proc_listchildpids")
private func c_proc_listchildpids(_ ppid: Int32, _ buffer: UnsafeMutableRawPointer?, _ buffersize: Int32) -> Int32

// MARK: - Signal Forwarding, Descendant Cleanup & Lock Helpers

private nonisolated(unsafe) var gChildPID: pid_t = -1
private nonisolated(unsafe) var gReceivedSignal: Int32 = 0

private func installSignalForwarding() {
    let handler: @convention(c) (Int32) -> Void = { sig in
        gReceivedSignal = sig
        let pid = gChildPID
        if pid > 1 {
            _ = kill(-pid, sig)
            _ = kill(pid, sig)
        }
    }
    signal(SIGINT, handler)
    signal(SIGTERM, handler)
    signal(SIGHUP, handler)
    signal(SIGPIPE, SIG_IGN)
}

private func isProcessAlive(_ pid: pid_t) -> Bool {
    guard pid > 1 else { return false }
    if kill(pid, 0) == 0 { return true }
    return errno == EPERM
}

private func collectDescendantPIDs(rootPID: pid_t) -> [pid_t] {
    var visited = Set<pid_t>([rootPID])
    var result: [pid_t] = []
    var queue: [pid_t] = [rootPID]
    var buf = [Int32](repeating: 0, count: 128)
    while !queue.isEmpty {
        let cur = queue.removeFirst()
        let rawCount = c_proc_listchildpids(cur, &buf, Int32(buf.count * MemoryLayout<Int32>.size))
        guard rawCount > 0 else { continue }
        for i in 0..<min(Int(rawCount), buf.count) {
            let child = pid_t(buf[i])
            if child > 1 && visited.insert(child).inserted {
                result.append(child)
                queue.append(child)
            }
        }
    }
    return result
}

private func forceKillTree(rootPID: pid_t, trackedDescendants: Set<pid_t>) {
    var all = trackedDescendants
    for d in collectDescendantPIDs(rootPID: rootPID) { all.insert(d) }
    _ = kill(-rootPID, SIGKILL)
    _ = kill(rootPID, SIGKILL)
    for pid in all where isProcessAlive(pid) {
        let pgid = getpgid(pid)
        if pgid == pid && pgid > 1 { _ = kill(-pgid, SIGKILL) }
        _ = kill(pid, SIGKILL)
    }
}

private func cleanupOrphanPoolLogs() {
    let tmpDir = FileManager.default.temporaryDirectory
    guard let items = try? FileManager.default.contentsOfDirectory(at: tmpDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
        return
    }
    let myPid = getpid()
    for url in items {
        let name = url.lastPathComponent
        guard name.hasPrefix("openag-pool-"), name.hasSuffix(".log") else { continue }
        let stem = name.dropFirst("openag-pool-".count).dropLast(".log".count)
        guard let dash = stem.firstIndex(of: "-"),
              let pidVal = Int32(stem[..<dash]),
              pidVal > 1, pidVal != myPid else { continue }
        if !isProcessAlive(pid_t(pidVal)) {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.withLock { value } }
    func set(_ next: T) { lock.withLock { value = next } }
}

private func makeAccountStore() -> AccountStore {
    if let custom = ProcessInfo.processInfo.environment["OPENAG_ACCOUNTS_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines),
       !custom.isEmpty {
        return AccountStore(fileURL: URL(fileURLWithPath: custom))
    }
    return AccountStore()
}

private func keychainRecoveryURL() -> URL {
    SystemOps.appSupportDirectory.appendingPathComponent(".agy-pool-orig-keychain")
}

private func withPoolFileLock<T>(_ body: () throws -> T) rethrows -> T {
    try CLICredentialStore.withKeychainLock(body)
}

/// Self-heals macOS Keychain if a previous `agy-pool` process was killed with `SIGKILL` (`kill -9`)
/// in the middle of its ~0.3s startup handshake. Must be called while holding `withPoolFileLock`.
private func recoverStaleKeychainIfNeededLocked() {
    let recURL = keychainRecoveryURL()
    guard FileManager.default.fileExists(atPath: recURL.path),
          let saved = try? String(contentsOf: recURL, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines),
          !saved.isEmpty else {
        return
    }
    if (try? CLICredentialStore.writeKeychainOnly(encodedValue: saved)) != nil {
        try? FileManager.default.removeItem(at: recURL)
    }
}

private func resolveRealAgyPath() -> String? {
    let fm = FileManager.default
    if let envPath = ProcessInfo.processInfo.environment["OPENAG_AGY_PATH"],
       !envPath.isEmpty, fm.isExecutableFile(atPath: envPath) {
        return envPath
    }
    if let discovered = SystemOps.discoverPath(for: .agy, customPath: nil),
       fm.isExecutableFile(atPath: discovered) {
        return discovered
    }
    for p in [
        fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/agy").path,
        "/opt/homebrew/bin/agy",
        "/usr/local/bin/agy"
    ] where fm.isExecutableFile(atPath: p) {
        return p
    }
    return nil
}

// MARK: - Parallel Read-Only Quota Refresh

private func fetchFreshQuota(_ account: ManagedAccount) async -> ManagedAccount {
    var acc = account
    do {
        var token = acc.token
        if token.isExpiredOrExpiringSoon {
            token = try await GoogleAPIClient.refreshAccessToken(refreshToken: token.refreshToken)
            acc.token = token
        }
        let quota: AccountQuota
        do {
            quota = try await GoogleAPIClient.fetchQuota(accessToken: token.accessToken)
        } catch GoogleAPIError.unauthorized {
            token = try await GoogleAPIClient.refreshAccessToken(refreshToken: token.refreshToken)
            acc.token = token
            quota = try await GoogleAPIClient.fetchQuota(accessToken: token.accessToken)
        }
        var merged = quota
        if merged.subscriptionTier == nil {
            merged.subscriptionTier = acc.quota?.subscriptionTier
            merged.tierDisplayName = acc.quota?.tierDisplayName
            merged.isTrial = acc.quota?.isTrial
        }
        acc.quota = merged
        acc.lastError = (merged.isForbidden && !merged.needsVerification)
            ? (merged.forbiddenReason ?? "Forbidden (403)")
            : nil
    } catch {
        // Preserve existing cached quota on transient network failure
    }
    return acc
}

private func refreshAccountsIfNeeded(
    store: AccountStore,
    accounts: [ManagedAccount],
    forceRefresh: Bool,
    cachedOnly: Bool,
    staleThresholdSeconds: Int64 = 60
) -> [ManagedAccount] {
    guard !cachedOnly else { return accounts }
    let now = Int64(Date().timeIntervalSince1970)
    let toRefresh = accounts.filter { acc in
        guard !acc.isDisabled else { return false }
        guard !acc.token.refreshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        if forceRefresh { return true }
        guard let lastUpdated = acc.quota?.lastUpdated else { return true }
        return (now - lastUpdated) >= staleThresholdSeconds
    }
    guard !toRefresh.isEmpty else { return accounts }

    let box = LockedBox<[ManagedAccount]>([])
    let sem = DispatchSemaphore(value: 0)
    Task.detached(priority: .userInitiated) {
        let updated: [ManagedAccount] = await withTaskGroup(of: ManagedAccount.self) { group in
            for acc in toRefresh {
                group.addTask { await fetchFreshQuota(acc) }
            }
            var out: [ManagedAccount] = []
            for await item in group { out.append(item) }
            return out
        }
        box.set(updated)
        sem.signal()
    }
    _ = sem.wait(timeout: .now() + 7.0)
    let refreshed = box.get()
    guard !refreshed.isEmpty else { return accounts }

    if let merged = try? store.mergeExisting(refreshed) {
        return merged.accounts
    }
    let byId = Dictionary(uniqueKeysWithValues: refreshed.map { ($0.id, $0) })
    return accounts.map { byId[$0.id] ?? $0 }
}

private func ensureFreshToken(_ account: ManagedAccount, store: AccountStore) -> ManagedAccount {
    var acc = account
    let now = Int64(Date().timeIntervalSince1970)
    let expirySec = acc.token.expiryTimestamp > 10_000_000_000 ? acc.token.expiryTimestamp / 1000 : acc.token.expiryTimestamp
    // Proactively refresh if expiring within 30 minutes so spawned `agy` keeps a valid in-memory token
    // and avoids rewriting ~/.gemini/antigravity-cli/antigravity-oauth-token mid-session.
    guard acc.token.accessToken.isEmpty || expirySec <= now + 1800 else {
        return acc
    }
    let box = LockedBox<OAuthTokenData?>(nil)
    let sem = DispatchSemaphore(value: 0)
    let rt = acc.token.refreshToken
    Task.detached(priority: .userInitiated) {
        if let fresh = try? await GoogleAPIClient.refreshAccessToken(refreshToken: rt) {
            box.set(fresh)
        }
        sem.signal()
    }
    _ = sem.wait(timeout: .now() + 6.0)
    if let fresh = box.get() {
        acc.token = fresh
        _ = try? store.updateToken(accountId: acc.id, email: acc.email, token: fresh, lastUsed: now)
    }
    return acc
}

// MARK: - Concurrent Isolated Multi-Account Spawn (POSIX flock + Self-Healing Keychain + Leases)

private func runIsolatedAgy(
    realAgyPath: String,
    selector: String,
    store: AccountStore,
    accounts: [ManagedAccount],
    modelHint: String?,
    agyArgs: [String],
    quietMeta: Bool
) -> Int32 {
    let fm = FileManager.default
    let tokenFileURL = fm.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity-cli/antigravity-oauth-token")

    // Pre-validate & pre-refresh token OUTSIDE flock so network calls never block sibling parallel spawns.
    // For dynamic selectors (`auto`/`pro`/`trial`), final lease-aware selection happens inside flock below
    // so simultaneous parallel calls deterministically spread across different accounts!
    let lowerSel = selector.lowercased()
    let isDynamicSelector = (lowerSel == "auto" || lowerSel == "pro" || lowerSel == "auto:pro" || lowerSel == "trial" || lowerSel == "auto:trial")

    var preparedAccounts = accounts
    if !isDynamicSelector {
        switch AGYPoolSelector.selectAccount(selector: selector, from: accounts, modelHint: modelHint) {
        case .success(let acc):
            let fresh = ensureFreshToken(acc, store: store)
            preparedAccounts = accounts.map { $0.id == fresh.id ? fresh : $0 }
        case .failure(let err):
            fputs("agy-pool: \(err.localizedDescription)\n", stderr)
            return 1
        }
    } else {
        // Pre-validate at least one candidate exists and proactively refresh top eligible candidates in parallel
        let initialCounts = AGYPoolLeaseStore.activeCounts()
        if case .failure(let err) = AGYPoolSelector.selectAccount(selector: selector, from: accounts, modelHint: modelHint, activeLeaseCounts: initialCounts) {
            fputs("agy-pool: \(err.localizedDescription)\n", stderr)
            return 1
        }
        let now = Int64(Date().timeIntervalSince1970)
        let tierFiltered: [ManagedAccount]
        if lowerSel == "pro" || lowerSel == "auto:pro" {
            tierFiltered = accounts.filter(\.isPaidNonTrial)
        } else if lowerSel == "trial" || lowerSel == "auto:trial" {
            tierFiltered = accounts.filter(\.isTrialSubscription)
        } else {
            tierFiltered = accounts
        }
        let candidatesToRefresh = tierFiltered.filter { acc in
            guard acc.isHealthyForUse, acc.supportsModel(modelHint) else { return false }
            let exp = acc.token.expiryTimestamp > 10_000_000_000 ? acc.token.expiryTimestamp / 1000 : acc.token.expiryTimestamp
            return acc.token.accessToken.isEmpty || exp <= now + 1800
        }
        if !candidatesToRefresh.isEmpty {
            let box = LockedBox<[ManagedAccount]>([])
            let sem = DispatchSemaphore(value: 0)
            Task.detached(priority: .userInitiated) {
                let updated: [ManagedAccount] = await withTaskGroup(of: ManagedAccount.self) { group in
                    for acc in candidatesToRefresh {
                        group.addTask {
                            var copy = acc
                            if let fresh = try? await GoogleAPIClient.refreshAccessToken(refreshToken: acc.token.refreshToken) {
                                copy.token = fresh
                                _ = try? store.updateToken(accountId: copy.id, email: copy.email, token: fresh, lastUsed: now)
                            }
                            return copy
                        }
                    }
                    var out: [ManagedAccount] = []
                    for await item in group { out.append(item) }
                    return out
                }
                box.set(updated)
                sem.signal()
            }
            _ = sem.wait(timeout: .now() + 6.0)
            let byId = Dictionary(uniqueKeysWithValues: box.get().map { ($0.id, $0) })
            preparedAccounts = accounts.map { byId[$0.id] ?? $0 }
        }
    }

    if gReceivedSignal != 0 {
        return 128 + gReceivedSignal
    }

    let userProvidedLog = CLIWrapperArgBuilder.extractLogFilePath(from: agyArgs)
    let tempLogURL: URL?
    let launchArgs: [String]
    if userProvidedLog != nil {
        tempLogURL = nil
        launchArgs = agyArgs
    } else {
        let u = fm.temporaryDirectory.appendingPathComponent("openag-pool-\(getpid())-\(UUID().uuidString.prefix(8)).log")
        fm.createFile(atPath: u.path, contents: nil, attributes: [.posixPermissions: 0o600])
        tempLogURL = u
        launchArgs = ["--log-file", u.path] + agyArgs
    }
    defer {
        if let u = tempLogURL {
            try? fm.removeItem(at: u)
        }
    }

    let monitorLogURL = tempLogURL ?? userProvidedLog.map { URL(fileURLWithPath: $0) }
    let logTailer = monitorLogURL.map { CLILogFileTailer(url: $0, startAtEnd: userProvidedLog != nil) }
    let myPID = getpid()

    // 1. Inside exclusive cross-process lock: recover any stale Keychain, pick least-busy account,
    // register live PID lease, stage target Keychain, spawn `agy`, wait for OAuth handshake, and restore Keychain!
    var targetAccount: ManagedAccount? = nil
    var spawnedPID: pid_t = -1
    var authenticatedEmail: String? = nil
    var conversationId: String? = nil
    var status: Int32 = 0
    var childExitedEarly = false
    var setupError: (code: Int32, message: String)? = nil

    withPoolFileLock {
        recoverStaleKeychainIfNeededLocked()

        if gReceivedSignal != 0 {
            setupError = (128 + gReceivedSignal, "")
            return
        }

        let liveCounts = AGYPoolLeaseStore.activeCounts()
        let selected: ManagedAccount
        switch AGYPoolSelector.selectAccount(selector: selector, from: preparedAccounts, modelHint: modelHint, activeLeaseCounts: liveCounts) {
        case .success(let acc):
            selected = acc
        case .failure(let err):
            setupError = (1, "agy-pool: \(err.localizedDescription)")
            return
        }
        targetAccount = selected

        // Register lease immediately under lock so concurrent `agy-pool run auto|trial|pro` calls spread across accounts
        AGYPoolLeaseStore.register(pid: myPID, accountId: selected.id)

        let origKeychain = CLICredentialStore.readRawKeychainSecret()
        let origTokenFileData = try? Data(contentsOf: tokenFileURL)

        let recURL = keychainRecoveryURL()
        if let origKC = origKeychain {
            try? SystemOps.atomicReplace(path: recURL.path, data: Data(origKC.utf8), mode: 0o600)
        }

        func restoreGlobalCredentialsLocked() {
            if let origKC = origKeychain {
                if (try? CLICredentialStore.writeKeychainOnly(encodedValue: origKC)) != nil {
                    try? fm.removeItem(at: recURL)
                }
            } else {
                try? fm.removeItem(at: recURL)
            }
            if let origData = origTokenFileData,
               let curData = try? Data(contentsOf: tokenFileURL),
               curData != origData,
               let curText = String(data: curData, encoding: .utf8),
               let snap = try? CLICredentialStore.parseCredentialPayload(curText),
               snap.refreshToken == selected.token.refreshToken {
                try? SystemOps.atomicReplace(path: tokenFileURL.path, data: origData, mode: 0o600)
            }
        }

        do {
            try CLICredentialStore.writeKeychainOnly(token: selected.token)
        } catch {
            restoreGlobalCredentialsLocked()
            AGYPoolLeaseStore.unregister(pid: myPID)
            setupError = (1, "agy-pool: failed to stage Keychain token: \(error.localizedDescription)")
            return
        }

        if gReceivedSignal != 0 {
            restoreGlobalCredentialsLocked()
            AGYPoolLeaseStore.unregister(pid: myPID)
            setupError = (128 + gReceivedSignal, "")
            return
        }

        var attr: posix_spawnattr_t?
        posix_spawnattr_init(&attr)
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETPGROUP))
        posix_spawnattr_setpgroup(&attr, 0)

        var cArgs: [UnsafeMutablePointer<CChar>?] = [strdup(realAgyPath)]
        for a in launchArgs { cArgs.append(strdup(a)) }
        cArgs.append(nil)

        var pid: pid_t = -1
        let rc = posix_spawn(&pid, realAgyPath, nil, &attr, &cArgs, environ)
        posix_spawnattr_destroy(&attr)
        for ptr in cArgs { if let ptr { free(ptr) } }

        if rc != 0 || pid <= 0 {
            restoreGlobalCredentialsLocked()
            AGYPoolLeaseStore.unregister(pid: myPID)
            setupError = (127, "agy-pool: failed to launch \(realAgyPath) (errno \(rc))")
            return
        }

        spawnedPID = pid
        gChildPID = pid

        // Wait up to 6.0s for `agy` to finish loading Keychain (`OAuth: authenticated successfully as ...`)
        let handshakeDeadline = Date().timeIntervalSince1970 + 6.0
        while Date().timeIntervalSince1970 < handshakeDeadline {
            if let sig = logTailer?.poll() {
                if let e = sig.authenticatedEmail { authenticatedEmail = e }
                if let c = sig.conversationId { conversationId = c }
            }
            if authenticatedEmail != nil {
                break
            }
            if gReceivedSignal != 0 {
                _ = kill(-spawnedPID, gReceivedSignal)
                _ = kill(spawnedPID, gReceivedSignal)
                break
            }
            let w = waitpid(spawnedPID, &status, WNOHANG)
            if w == spawnedPID {
                childExitedEarly = true
                break
            }
            usleep(20_000)
        }

        restoreGlobalCredentialsLocked()
    }

    if let err = setupError {
        if !err.message.isEmpty { fputs("\(err.message)\n", stderr) }
        return err.code
    }
    guard let chosenAccount = targetAccount, spawnedPID > 0 else {
        return 1
    }

    defer {
        withPoolFileLock {
            AGYPoolLeaseStore.unregister(pid: myPID)
            // Post-exit safety check under lock: if a long run refreshed its token into antigravity-oauth-token,
            // restore the file to match the current global Keychain account.
            if let currentKC = CLICredentialStore.readRawKeychainSecret(),
               let decodedKC = try? CLICredentialStore.decodeGoKeyringValue(currentKC),
               let kcSnap = try? CLICredentialStore.parseCredentialPayload(decodedKC),
               kcSnap.refreshToken != chosenAccount.token.refreshToken,
               let curFile = try? String(contentsOf: tokenFileURL, encoding: .utf8),
               let fileSnap = try? CLICredentialStore.parseCredentialPayload(curFile),
               fileSnap.refreshToken == chosenAccount.token.refreshToken {
                try? SystemOps.atomicReplace(path: tokenFileURL.path, data: Data(decodedKC.utf8), mode: 0o600)
            }
        }
    }

    if let authEmail = authenticatedEmail,
       authEmail.caseInsensitiveCompare(chosenAccount.email) != .orderedSame {
        fputs("agy-pool: warning: expected \(chosenAccount.email) but agy authenticated as \(authEmail)\n", stderr)
    }

    // 2. Outside flock: wait for `agy` completely in parallel with any other `agy-pool run` sessions!
    var trackedDescendants = Set<pid_t>()
    var signalEscalationDeadline: TimeInterval? = nil
    if !childExitedEarly {
        while true {
            let w = waitpid(spawnedPID, &status, WNOHANG)
            if w == spawnedPID || (w < 0 && errno == ECHILD) {
                break
            }
            for d in collectDescendantPIDs(rootPID: spawnedPID) {
                trackedDescendants.insert(d)
            }
            if conversationId == nil, let sig = logTailer?.poll(), let c = sig.conversationId {
                conversationId = c
            }
            if gReceivedSignal != 0 {
                if signalEscalationDeadline == nil {
                    _ = kill(-spawnedPID, SIGTERM)
                    _ = kill(spawnedPID, SIGTERM)
                    signalEscalationDeadline = Date().timeIntervalSince1970 + 2.5
                } else if Date().timeIntervalSince1970 >= signalEscalationDeadline! {
                    forceKillTree(rootPID: spawnedPID, trackedDescendants: trackedDescendants)
                    _ = waitpid(spawnedPID, &status, 0)
                    break
                }
            }
            usleep(80_000)
        }
    }

    // Clean up any surviving grandchildren if we were cancelled
    if gReceivedSignal != 0 {
        let survivors = trackedDescendants.filter { isProcessAlive($0) }
        if !survivors.isEmpty {
            forceKillTree(rootPID: spawnedPID, trackedDescendants: survivors)
        }
    }

    if let sig = logTailer?.poll() {
        if let e = sig.authenticatedEmail { authenticatedEmail = e }
        if let c = sig.conversationId { conversationId = c }
    }
    gChildPID = -1

    let exitCode: Int32 = {
        if gReceivedSignal != 0 { return 128 + gReceivedSignal }
        return (status & 0x7F) == 0 ? ((status >> 8) & 0xFF) : (128 + (status & 0x7F))
    }()

    // If `agy` failed (e.g. hit 429 quota), refresh just this account's quota so subsequent `agy-pool ls`/`run auto`
    // immediately see the updated remaining percentage.
    if exitCode != 0 && gReceivedSignal == 0 {
        let sem = DispatchSemaphore(value: 0)
        Task.detached(priority: .utility) {
            let updated = await fetchFreshQuota(chosenAccount)
            _ = try? store.mergeExisting([updated])
            sem.signal()
        }
        _ = sem.wait(timeout: .now() + 3.0)
    }

    if !quietMeta {
        let acct = authenticatedEmail ?? chosenAccount.email
        if let cid = conversationId {
            fputs("[agy-pool] \(acct) conv=\(cid)\n", stderr)
        } else {
            fputs("[agy-pool] \(acct)\n", stderr)
        }
    }

    return exitCode
}

// MARK: - CLI Entrypoint

private func printUsage() {
    print("""
    agy-pool — multi-account quota viewer & concurrent launcher for `agy`
    Usage:
      agy-pool ls [--cached|--refresh]          Compact quotas & model caps (neon+helium+claude vs helium-only)
      agy-pool pick [model] [--tier pro|trial]  Print best idle account email for model/tier
      agy-pool run <acct|auto|pro|trial> [-m <model>] [agy flags...] -p "<prompt>"
        acct: 1-based index, email/prefix (e.g. alice, work), auto, pro, or trial
        -m aliases: helium[-low|medium|high|xhigh], neon[-low|medium|high|xhigh], hydro, carbon, opus, sonnet
        Supports parallel multi-account sessions without changing global `agy` account.
    """)
}

private func runMain() -> Int32 {
    installSignalForwarding()
    cleanupOrphanPoolLogs()

    let args = Array(CommandLine.arguments.dropFirst())
    guard let cmd = args.first?.lowercased() else {
        printUsage()
        return 0
    }
    let rest = Array(args.dropFirst())
    let store = makeAccountStore()

    switch cmd {
    case "-h", "--help", "help":
        printUsage()
        return 0

    case "ls", "list", "status":
        let currentCredSnap: CLICredentialSnapshot? = withPoolFileLock {
            recoverStaleKeychainIfNeededLocked()
            return CLICredentialStore.readCurrentCLICredentials()
        }
        let forceRefresh = rest.contains("--refresh") || rest.contains("-r")
        let cachedOnly = rest.contains("--cached") || rest.contains("-c")
        let loaded = store.load().accounts
        let accounts = refreshAccountsIfNeeded(
            store: store,
            accounts: loaded,
            forceRefresh: forceRefresh,
            cachedOnly: cachedOnly
        )
        let activeEmail: String? = currentCredSnap.flatMap { snap in
            accounts.first(where: { $0.token.refreshToken == snap.refreshToken })?.email
        }
        let leaseCounts = AGYPoolLeaseStore.activeCounts()
        print(AGYPoolFormatter.formatCompactTable(accounts: accounts, activeEmail: activeEmail, activeLeaseCounts: leaseCounts))
        return 0

    case "pick":
        withPoolFileLock { recoverStaleKeychainIfNeededLocked() }
        var modelArg: String? = nil
        var selector = "auto"
        var cachedOnly = false
        var i = 0
        while i < rest.count {
            let a = rest[i]
            if a == "--cached" || a == "-c" {
                cachedOnly = true; i += 1; continue
            }
            if a == "--tier", i + 1 < rest.count {
                selector = rest[i + 1]; i += 2; continue
            }
            if a.hasPrefix("--tier=") {
                selector = String(a.dropFirst("--tier=".count)); i += 1; continue
            }
            if !a.hasPrefix("-") && modelArg == nil {
                modelArg = AGYPoolSelector.normalizeModelID(a)
            }
            i += 1
        }
        let loaded = store.load().accounts
        let accounts = refreshAccountsIfNeeded(store: store, accounts: loaded, forceRefresh: false, cachedOnly: cachedOnly, staleThresholdSeconds: 20)
        let leaseCounts = AGYPoolLeaseStore.activeCounts()
        switch AGYPoolSelector.selectAccount(selector: selector, from: accounts, modelHint: modelArg, activeLeaseCounts: leaseCounts) {
        case .success(let acc):
            let caps = AGYPoolFormatter.capabilityTag(for: acc)
            let pct = acc.effectiveQuotaPercentage(forModelHint: modelArg)
            print("\(acc.email) \(caps) \(pct)%")
            return 0
        case .failure(let err):
            fputs("agy-pool: \(err.localizedDescription)\n", stderr)
            return 1
        }

    case "run":
        guard let selector = rest.first, !selector.isEmpty else {
            fputs("agy-pool: missing account selector (use `agy-pool run <acct|auto|pro|trial> ...`)\n", stderr)
            return 2
        }
        guard let realAgy = resolveRealAgyPath() else {
            fputs("agy-pool: real `agy` binary not found (expected ~/.local/bin/agy)\n", stderr)
            return 127
        }
        let prepared = AGYPoolSelector.prepareAgyArguments(from: Array(rest.dropFirst()))
        let loaded = store.load().accounts
        let lowerSel = selector.lowercased()
        let needsQuotaRefresh = (lowerSel == "auto" || lowerSel == "pro" || lowerSel == "auto:pro" || lowerSel == "trial" || lowerSel == "auto:trial")
        let accounts = refreshAccountsIfNeeded(
            store: store,
            accounts: loaded,
            forceRefresh: false,
            cachedOnly: !needsQuotaRefresh,
            staleThresholdSeconds: 20
        )
        return runIsolatedAgy(
            realAgyPath: realAgy,
            selector: selector,
            store: store,
            accounts: accounts,
            modelHint: prepared.modelHint,
            agyArgs: prepared.agyArgs,
            quietMeta: prepared.quietMeta
        )

    default:
        fputs("agy-pool: unknown subcommand '\(cmd)' (use: ls, pick, run)\n", stderr)
        return 2
    }
}

exit(runMain())
