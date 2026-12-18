import Darwin
import Foundation
import OpenAGCore

// MARK: - Signal Forwarding & Lock Helpers

private nonisolated(unsafe) var gChildPID: pid_t = -1

private func installSignalForwarding() {
    let handler: @convention(c) (Int32) -> Void = { sig in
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
    // Proactively refresh if expiring within 15 minutes so spawned `agy` keeps a valid in-memory token for ~45-59m
    // and never needs to rewrite ~/.gemini/antigravity-cli/antigravity-oauth-token mid-session.
    guard acc.token.accessToken.isEmpty || expirySec <= now + 900 else {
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

// MARK: - Concurrent Isolated Multi-Account Spawn (POSIX flock Keychain Handshake)

private func spawnIsolatedAgy(
    realAgyPath: String,
    targetAccount: ManagedAccount,
    agyArgs: [String],
    quietMeta: Bool
) -> Int32 {
    let fm = FileManager.default
    let appSupport = SystemOps.appSupportDirectory
    try? fm.createDirectory(at: appSupport, withIntermediateDirectories: true)
    let lockPath = appSupport.appendingPathComponent(".agy-pool-auth.lock").path
    let tokenFileURL = fm.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity-cli/antigravity-oauth-token")

    let userProvidedLog = CLIWrapperArgBuilder.extractLogFilePath(from: agyArgs)
    let tempLogURL: URL?
    var launchArgs: [String] = []
    if let userLog = userProvidedLog {
        tempLogURL = nil
        launchArgs = agyArgs
        _ = userLog
    } else {
        let u = fm.temporaryDirectory.appendingPathComponent("openag-pool-\(getpid())-\(UUID().uuidString.prefix(8)).log")
        fm.createFile(atPath: u.path, contents: nil, attributes: [.posixPermissions: 0o600])
        tempLogURL = u
        // Place `--log-file` BEFORE subcommands/flags so `agy` accepts it for both print mode and subcommands
        launchArgs = ["--log-file", u.path] + agyArgs
    }
    defer {
        if let u = tempLogURL {
            try? fm.removeItem(at: u)
        }
    }

    let monitorLogURL = tempLogURL ?? userProvidedLog.map { URL(fileURLWithPath: $0) }
    let logTailer = monitorLogURL.map { CLILogFileTailer(url: $0, startAtEnd: userProvidedLog != nil) }

    // 1. Acquire exclusive cross-process lock ONLY for the brief (~100-400ms) OAuth handshake
    let lockFD = open(lockPath, O_CREAT | O_RDWR, 0o600)
    if lockFD >= 0 {
        _ = flock(lockFD, LOCK_EX)
    }

    let origKeychain = CLICredentialStore.readRawKeychainSecret()
    let origTokenFileData = try? Data(contentsOf: tokenFileURL)
    var spawnedPID: pid_t = -1
    var authenticatedEmail: String? = nil
    var conversationId: String? = nil

    func restoreGlobalCredentials() {
        if let origKC = origKeychain {
            try? CLICredentialStore.writeKeychainOnly(encodedValue: origKC)
        }
        // If `agy` touched antigravity-oauth-token with targetAccount's token during startup, restore original file
        // so open interactive `agy-pty` sessions never see a spurious credential change!
        if let origData = origTokenFileData,
           let curData = try? Data(contentsOf: tokenFileURL),
           curData != origData,
           let curText = String(data: curData, encoding: .utf8),
           let snap = try? CLICredentialStore.parseCredentialPayload(curText),
           snap.refreshToken == targetAccount.token.refreshToken {
            try? SystemOps.atomicReplace(path: tokenFileURL.path, data: origData, mode: 0o600)
        }
    }

    do {
        try CLICredentialStore.writeKeychainOnly(token: targetAccount.token)
    } catch {
        if lockFD >= 0 {
            _ = flock(lockFD, LOCK_UN)
            close(lockFD)
        }
        fputs("agy-pool: failed to stage Keychain token: \(error.localizedDescription)\n", stderr)
        return 1
    }

    // Spawn `agy` in its own process group (`POSIX_SPAWN_SETPGROUP`) so Ctrl-C/SIGTERM cleanly cleans up descendants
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
        restoreGlobalCredentials()
        if lockFD >= 0 {
            _ = flock(lockFD, LOCK_UN)
            close(lockFD)
        }
        fputs("agy-pool: failed to launch \(realAgyPath) (errno \(rc))\n", stderr)
        return 127
    }

    spawnedPID = pid
    gChildPID = pid

    // Wait up to 6.0s for `agy` to finish reading Keychain (`OAuth: authenticated successfully as ...`)
    let handshakeDeadline = Date().timeIntervalSince1970 + 6.0
    var status: Int32 = 0
    var childExitedEarly = false

    while Date().timeIntervalSince1970 < handshakeDeadline {
        if let sig = logTailer?.poll() {
            if let e = sig.authenticatedEmail { authenticatedEmail = e }
            if let c = sig.conversationId { conversationId = c }
        }
        if authenticatedEmail != nil {
            break
        }
        let w = waitpid(spawnedPID, &status, WNOHANG)
        if w == spawnedPID {
            childExitedEarly = true
            break
        }
        usleep(20_000)
    }

    // 2. Immediately restore global Keychain and release lock — `agy` now runs in parallel in its own memory!
    restoreGlobalCredentials()
    if lockFD >= 0 {
        _ = flock(lockFD, LOCK_UN)
        close(lockFD)
    }

    // 3. Wait for child `agy` to finish completely (completely parallel with any other `agy-pool run` sessions!)
    if !childExitedEarly {
        while true {
            let w = waitpid(spawnedPID, &status, WNOHANG)
            if w == spawnedPID || (w < 0 && errno == ECHILD) {
                break
            }
            if conversationId == nil, let sig = logTailer?.poll(), let c = sig.conversationId {
                conversationId = c
            }
            usleep(80_000)
        }
    }
    if let sig = logTailer?.poll() {
        if let e = sig.authenticatedEmail { authenticatedEmail = e }
        if let c = sig.conversationId { conversationId = c }
    }
    gChildPID = -1

    // Post-exit safety check: if a >55m session refreshed its token back to antigravity-oauth-token, restore it to match Keychain
    if let currentKC = CLICredentialStore.readRawKeychainSecret(),
       let decodedKC = try? CLICredentialStore.decodeGoKeyringValue(currentKC),
       let kcSnap = try? CLICredentialStore.parseCredentialPayload(decodedKC),
       kcSnap.refreshToken != targetAccount.token.refreshToken,
       let curFile = try? String(contentsOf: tokenFileURL, encoding: .utf8),
       let fileSnap = try? CLICredentialStore.parseCredentialPayload(curFile),
       fileSnap.refreshToken == targetAccount.token.refreshToken {
        try? SystemOps.atomicReplace(path: tokenFileURL.path, data: Data(decodedKC.utf8), mode: 0o600)
    }

    if !quietMeta {
        let acct = authenticatedEmail ?? targetAccount.email
        if let cid = conversationId {
            fputs("[agy-pool] \(acct) conv=\(cid)\n", stderr)
        } else {
            fputs("[agy-pool] \(acct)\n", stderr)
        }
    }

    return (status & 0x7F) == 0 ? ((status >> 8) & 0xFF) : (128 + (status & 0x7F))
}

// MARK: - CLI Entrypoint

private func printUsage() {
    print("""
    agy-pool — multi-account quota viewer & concurrent launcher for `agy`
    Usage:
      agy-pool ls [--cached|--refresh]          Compact quotas & model caps (neon+hydro+claude vs hydro-only)
      agy-pool pick [model] [--tier pro|trial]  Print best account email for model/tier
      agy-pool run <acct|auto|pro|trial> [-m <model>] [agy flags...] -p "<prompt>"
        acct: 1-based index, email/prefix (e.g. alice, work), auto, pro, or trial
        -m aliases: neon[-low|medium|high|xhigh], hydro[-low|medium|high|xhigh], carbon, opus, sonnet
        Supports parallel multi-account sessions without changing global `agy` account.
    """)
}

private func runMain() -> Int32 {
    installSignalForwarding()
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
        let forceRefresh = rest.contains("--refresh") || rest.contains("-r")
        let cachedOnly = rest.contains("--cached") || rest.contains("-c")
        let loaded = store.load().accounts
        let accounts = refreshAccountsIfNeeded(
            store: store,
            accounts: loaded,
            forceRefresh: forceRefresh,
            cachedOnly: cachedOnly
        )
        let activeEmail: String? = {
            guard let snap = CLICredentialStore.readCurrentCLICredentials() else { return nil }
            return accounts.first(where: { $0.token.refreshToken == snap.refreshToken })?.email
        }()
        print(AGYPoolFormatter.formatCompactTable(accounts: accounts, activeEmail: activeEmail))
        return 0

    case "pick":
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
        let accounts = refreshAccountsIfNeeded(store: store, accounts: loaded, forceRefresh: false, cachedOnly: cachedOnly)
        switch AGYPoolSelector.selectAccount(selector: selector, from: accounts, modelHint: modelArg) {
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
            staleThresholdSeconds: 60
        )
        let target: ManagedAccount
        switch AGYPoolSelector.selectAccount(selector: selector, from: accounts, modelHint: prepared.modelHint) {
        case .success(let acc):
            target = ensureFreshToken(acc, store: store)
        case .failure(let err):
            fputs("agy-pool: \(err.localizedDescription)\n", stderr)
            return 1
        }
        return spawnIsolatedAgy(
            realAgyPath: realAgy,
            targetAccount: target,
            agyArgs: prepared.agyArgs,
            quietMeta: prepared.quietMeta
        )

    default:
        fputs("agy-pool: unknown subcommand '\(cmd)' (use: ls, pick, run)\n", stderr)
        return 2
    }
}

exit(runMain())
