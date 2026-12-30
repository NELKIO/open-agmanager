import Darwin
import Foundation
import OpenAGCore

// Process-lifetime, initialized before publishing the handler. Only the supervisor reads.
private let termination: CLISignalPipe = {
    do { return try CLISignalPipe() }
    catch { fputs("agy-pool: cannot initialize signal pipe\n", stderr); exit(1) }
}()

private func cancelled() -> Bool { termination.pending() }
private func checkCancellation() throws { if cancelled() { throw CancellationError() } }
private func warn(_ text: String) { fputs("agy-pool: \(terminalSafe(text))\n", stderr) }

private func installSignalForwarding() {
    _ = termination.writeFD
    let handler: @convention(c) (Int32) -> Void = { sig in
        let saved = errno
        var byte = UInt8(truncatingIfNeeded: sig)
        while Darwin.write(termination.writeFD, &byte, 1) < 0 && errno == EINTR {}
        errno = saved
    }
    signal(SIGCHLD, SIG_DFL)
    for sig in [SIGINT, SIGTERM, SIGHUP] { signal(sig, handler) }
    for sig in [SIGPIPE, SIGTTOU, SIGTTIN] { signal(sig, SIG_IGN) }
}

private func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
private func unsafeLogin(_ message: String) -> CLICredentialError { .securityFailed(message) }

private func makeAccountStore() -> AccountStore {
    if let path = ProcessInfo.processInfo.environment["OPENAG_ACCOUNTS_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty {
        return AccountStore(fileURL: URL(fileURLWithPath: path))
    }
    return AccountStore()
}

private func resolveRealAgyPath() -> String? {
    let fm = FileManager.default
    if let path = ProcessInfo.processInfo.environment["OPENAG_AGY_PATH"], fm.isExecutableFile(atPath: path) { return path }
    if let path = SystemOps.discoverPath(for: .agy, customPath: nil), fm.isExecutableFile(atPath: path) { return path }
    return [fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/agy").path,
            "/opt/homebrew/bin/agy", "/usr/local/bin/agy"].first(where: fm.isExecutableFile(atPath:))
}

private func accountsForSelection(_ store: AccountStore, cached: Bool, staleAfter: Int64) throws -> [ManagedAccount] {
    let accounts = try store.loadForCLI(isCancelled: cancelled).accounts
    guard !cached else { return accounts }
    let cutoff = Int64(Date().timeIntervalSince1970) - staleAfter
    let stale = accounts.filter {
        !$0.isDisabled && !$0.token.refreshToken.isEmpty && (staleAfter == 0 || ($0.quota?.lastUpdated ?? 0) <= cutoff)
    }
    _ = AGYPoolRefresh.collect(stale, timeout: 7, isCancelled: cancelled) { account in
        try? await AGYPoolRefresh.probe(account, store: store)
    }
    try checkCancellation()
    return try store.loadForCLI(isCancelled: cancelled).accounts
}

// MARK: - Child ownership

private final class PoolChild {
    private var pid: pid_t = -1
    private var transferredTTY = false
    private let parentGroup = getpgrp()
    private(set) var exitCode: Int32?
    private(set) var conversation: String?
    private let tailer: CLILogFileTailer

    init(log: CLIPrivateLog) { tailer = CLILogFileTailer(url: log.url) }

    private func restoreTTY() {
        if transferredTTY {
            let foreground = tcgetpgrp(STDIN_FILENO)
            if foreground == pid || foreground == 0 { _ = tcsetpgrp(STDIN_FILENO, parentGroup) }
            transferredTTY = false
        }
    }

    private func handOffTTY() throws {
        guard tcgetpgrp(STDIN_FILENO) == parentGroup, tcsetpgrp(STDIN_FILENO, pid) == 0 else { throw posixError() }
        transferredTTY = true
    }

    func start(path: String, args: [String], email: String) throws {
        let interactive = !CLIWrapperArgBuilder.shouldPassthrough(args: args, isTTY: true, env: [:])
        let handOff = interactive && isatty(STDIN_FILENO) == 1 && tcgetpgrp(STDIN_FILENO) == parentGroup
        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else { throw POSIXError(.ENOMEM) }
        defer { posix_spawnattr_destroy(&attr) }
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for sig in [SIGPIPE, SIGINT, SIGTERM, SIGHUP, SIGTTOU, SIGTTIN, SIGTSTP] { sigaddset(&defaults, sig) }
        var flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF)
        if handOff { flags |= Int16(POSIX_SPAWN_START_SUSPENDED) }
        guard posix_spawnattr_setsigdefault(&attr, &defaults) == 0,
              posix_spawnattr_setflags(&attr, flags) == 0,
              posix_spawnattr_setpgroup(&attr, 0) == 0 else { throw POSIXError(.EINVAL) }
        var argv = ([path] + args).map { strdup($0) }
        defer { for ptr in argv { free(ptr) } }
        guard !argv.contains(nil) else { throw POSIXError(.ENOMEM) }
        argv.append(nil)
        try checkCancellation()
        var spawned: pid_t = -1
        let rc = posix_spawn(&spawned, path, nil, &attr, &argv, environ)
        guard rc == 0, spawned > 1 else { throw POSIXError(POSIXErrorCode(rawValue: rc) ?? .EIO) }
        pid = spawned
        if handOff {
            try handOffTTY()
            guard kill(pid, SIGCONT) == 0 else { throw posixError() }
        }
        let deadline = DispatchTime.now() + 6
        while DispatchTime.now() < deadline {
            try checkCancellation()
            if let authenticated = pollLog() {
                guard authenticated.caseInsensitiveCompare(email) == .orderedSame else { break }
                return
            }
            if exitCode != nil { break }
            try observe(handshake: true)
            if exitCode == nil { _ = termination.pending(timeoutMS: 20) }
        }
        throw unsafeLogin("failed to confirm authentication as the selected account")
    }

    @discardableResult private func pollLog() -> String? {
        let signals = tailer.poll()
        conversation = signals?.conversationId ?? conversation
        return signals?.authenticatedEmail
    }

    private func observe(handshake: Bool) throws {
        var status: Int32 = 0
        let w = waitpid(pid, &status, WNOHANG | WUNTRACED)
        if w < 0 && errno != EINTR {
            let error = posixError()
            if errno == ECHILD { exitCode = 1; restoreTTY() }
            throw error
        }
        guard w == pid else { return }
        if status & 0x7f == 0x7f {
            let sig = (status >> 8) & 0xff
            guard !handshake, [SIGTSTP, SIGTTIN, SIGTTOU].contains(sig) else {
                throw unsafeLogin("child stopped (signal \(sig)); pass -p for background runs")
            }
            let owned = transferredTTY
            restoreTTY()
            signal(SIGTSTP, SIG_DFL)
            _ = kill(0, SIGTSTP)
            try checkCancellation()
            if owned { try handOffTTY() }
            _ = kill(-pid, SIGCONT)
        } else {
            exitCode = status & 0x7f == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
            restoreTTY()
        }
    }

    // Do not reap the leader until after the final group signal: it pins the PGID.
    func stop(_ sig: Int32 = SIGTERM) {
        guard pid > 1, exitCode == nil else { return }
        defer { restoreTTY() }
        _ = kill(-pid, sig)
        _ = kill(-pid, SIGCONT)
        let deadline = DispatchTime.now() + 2.5
        while DispatchTime.now() < deadline {
            var info = siginfo_t()
            let rc = waitid(P_PID, id_t(pid), &info, WNOHANG | WNOWAIT | WEXITED)
            if rc < 0 && errno == ECHILD { exitCode = 1; return }
            if rc == 0 && info.si_pid == pid { break }
            usleep(40_000)
        }
        _ = kill(-pid, SIGKILL)
        while waitpid(pid, nil, 0) < 0 && errno == EINTR {}
        exitCode = 128 + sig
    }

    func supervise() -> Int32 {
        while exitCode == nil {
            if let sig = termination.readSignal() { stop(sig); break }
            do { try observe(handshake: false) }
            catch { warn(error.localizedDescription); stop(); break }
            if conversation == nil { pollLog() }
            if exitCode == nil { _ = termination.pending(timeoutMS: 80) }
        }
        pollLog()
        return exitCode ?? 1
    }
}

// MARK: - Credential transaction (all methods called under the shared lock)

private let marker = SystemOps.appSupportDirectory.appendingPathComponent(".agy-pool-in-progress")
private let tokenURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".gemini/antigravity-cli/antigravity-oauth-token")

private func refreshToken(of secret: String) throws -> String {
    try CLICredentialStore.parseCredentialPayload(CLICredentialStore.decodeGoKeyringValue(secret)).refreshToken
}

private func fileBytes() throws -> Data? {
    guard try CLICredentialStore.tokenFileCredentialLocked() != nil else { return nil }
    return try Data(contentsOf: tokenURL)
}

private struct PoolLease {
    let selected: ManagedAccount
    let owner: CLICredentialStore.GlobalOwner
    // Only verified owner snapshots may survive the handshake, even if a sibling refreshed mid-session.
    let baselineKey: String?
    let baselineFile: Data?

    static func launch(store: AccountStore, selector: String, pinned: ManagedAccount?, model: String?,
                       child: PoolChild, path: String, args: [String]) throws -> PoolLease {
        try checkCancellation()
        let legacy = SystemOps.appSupportDirectory.appendingPathComponent(".agy-pool-orig-keychain")
        for url in [legacy, marker] {
            var st = stat()
            guard lstat(url.path, &st) < 0 && errno == ENOENT else {
                throw unsafeLogin("interrupted launch; verify or reselect the active CLI login before removing \(url.path)")
            }
        }
        // Pre-refreshes were checked and committed immediately, so disk already includes rotations.
        let accounts = try store.loadForCLI(isCancelled: cancelled).accounts
        let counts = try AGYPoolLeaseStore.activeCounts()
        let selected: ManagedAccount
        if let pinned {
            guard let same = accounts.first(where: { $0.id == pinned.id }),
                  same.email.caseInsensitiveCompare(pinned.email) == .orderedSame else { throw POSIXError(.ESTALE) }
            selected = try AGYPoolSelector.validate(same, modelHint: model).get()
        } else {
            selected = try AGYPoolSelector.selectAccount(selector: selector, from: accounts.filter { !$0.token.isExpiredOrExpiringSoon },
                                                         modelHint: model, activeLeaseCounts: counts).get()
        }
        guard !selected.token.isExpiredOrExpiringSoon else { throw unsafeLogin("selected credential could not be refreshed") }
        if !counts.isEmpty, try CLICredentialStore.readGlobalOwnerLocked() == nil {
            throw unsafeLogin("cannot verify baseline while legacy sessions are running")
        }
        let leased = Set(accounts.filter { counts[$0.id] != nil }.map(\.token.refreshToken))
        let owner = try CLICredentialStore.establishBaselineOwnerLocked(leasedRefreshTokens: leased)
        let original = try CLICredentialStore.snapshotKeychainSecret()
        let file = try fileBytes()
        let keyToken = try original.map { try refreshToken(of: $0) }
        let fileToken = try file.map { try CLICredentialStore.parseCredentialPayload(String(decoding: $0, as: UTF8.self)).refreshToken }
        for token in [keyToken, fileToken].compactMap({ $0 }) where token != owner.refreshToken && !leased.contains(token) {
            throw unsafeLogin("CLI login differs from recorded owner; verify or reselect it first")
        }
        guard try keyToken != nil || fileToken != nil || CLICredentialStore.globalSnapshotLocked().credential?.refreshToken == owner.refreshToken else {
            throw unsafeLogin("missing current CLI login")
        }
        let knownKey = keyToken == owner.refreshToken ? original : nil
        let knownFile = fileToken == owner.refreshToken ? file : nil
        // If a sibling wrote one of the destinations, normalize it to the verified owner now.
        // If neither the other destination nor disk can supply that owner, refuse to overlap.
        var key = knownKey
        var bytes = knownFile
        if (original != nil && key == nil) || (file != nil && bytes == nil) {
            let json: String
            if let knownKey { json = try CLICredentialStore.decodeGoKeyringValue(knownKey) }
            else if let knownFile { json = String(decoding: knownFile, as: UTF8.self) }
            else if let account = accounts.first(where: { $0.token.refreshToken == owner.refreshToken }) {
                json = try CLICredentialStore.buildKeyringJSONPayload(token: account.token)
            } else { throw unsafeLogin("cannot resolve baseline owner") }
            if original != nil && key == nil { key = CLICredentialStore.encodeGoKeyringValue(json) }
            if file != nil && bytes == nil { bytes = Data(json.utf8) }
        }
        let lease = PoolLease(selected: selected, owner: owner, baselineKey: key, baselineFile: bytes)
        let staged = CLICredentialStore.encodeGoKeyringValue(try CLICredentialStore.buildKeyringJSONPayload(token: selected.token))
        try checkCancellation()
        try AGYPoolLeaseStore.register(pid: getpid(), accountId: selected.id)
        var launched = false
        defer {
            if !launched {
                do { try AGYPoolLeaseStore.unregister(pid: getpid()) }
                catch { warn("could not unregister failed launch") }
            }
        }
        let fd = open(marker.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw posixError() }
        close(fd)
        var launchError: Error?
        do {
            try checkCancellation()
            try CLICredentialStore.writeKeychainOnly(encodedValue: staged)
            try checkCancellation()
            try child.start(path: path, args: args, email: selected.email)
            try checkCancellation()
        } catch { child.stop(); launchError = error }

        func rollbackKey() throws {
            let current = try CLICredentialStore.snapshotKeychainSecret()
            guard current != key else { return }
            if let current, current != original && current != staged {
                guard try refreshToken(of: current) == selected.token.refreshToken else { throw unsafeLogin("CLI login changed during launch") }
            }
            try CLICredentialStore.restoreKeychainSecret(key)
        }
        var rollbackFailed = false
        do { try rollbackKey() }
        catch {
            child.stop()
            launchError = error
            do { try rollbackKey() } catch { rollbackFailed = true }
        }
        do {
            let current = try fileBytes()
            if current != bytes {
                if let current, current != file {
                    guard try CLICredentialStore.parseCredentialPayload(String(decoding: current, as: UTF8.self)).refreshToken == selected.token.refreshToken
                    else { throw unsafeLogin("CLI token file changed during launch") }
                }
                if let bytes { try SystemOps.atomicReplace(path: tokenURL.path, data: bytes, mode: 0o600) }
                else if current != nil { try FileManager.default.removeItem(at: tokenURL) }
            }
        } catch { rollbackFailed = true }
        guard !rollbackFailed, unlink(marker.path) == 0 else {
            child.stop()
            throw unsafeLogin("credential rollback failed; verify active CLI login and token file")
        }
        if let launchError { throw launchError }
        launched = true
        return lease
    }

    func finish(store: AccountStore) throws {
        var failure: Error?
        do { try AGYPoolLeaseStore.unregister(pid: getpid()) } catch { failure = error }
        let token = selected.token.refreshToken
        guard let currentOwner = try CLICredentialStore.readGlobalOwnerLocked() else { throw POSIXError(.ESTALE) }
        if currentOwner.refreshToken != token {
            // A newer manual switch supersedes BOTH launch snapshots, even if it switched back.
            let changed = currentOwner != owner
            func replacement() throws -> String {
                let accounts = try store.loadForCLI(isCancelled: cancelled).accounts
                guard let target = accounts.first(where: { $0.token.refreshToken == currentOwner.refreshToken }) else {
                    throw unsafeLogin("cannot resolve current CLI owner")
                }
                return try CLICredentialStore.buildKeyringJSONPayload(token: target.token)
            }
            do {
                if let current = try CLICredentialStore.snapshotKeychainSecret(), try refreshToken(of: current) == token {
                    let secret = try changed ? CLICredentialStore.encodeGoKeyringValue(replacement()) : baselineKey
                    if try CLICredentialStore.snapshotKeychainSecret() == current { try CLICredentialStore.restoreKeychainSecret(secret) }
                }
            } catch { failure = error }
            do {
                if try CLICredentialStore.tokenFileCredentialLocked()?.refreshToken == token {
                    let bytes = try changed ? Data(replacement().utf8) : baselineFile
                    guard try CLICredentialStore.restoreTokenFileIfOwnedLocked(by: token, original: bytes, expectedOwner: currentOwner)
                    else { throw POSIXError(.ESTALE) }
                }
            } catch { failure = error }
        }
        if let failure { throw failure }
    }
}

private func runIsolatedAgy(path: String, selector: String, store: AccountStore, model: String?, args: [String], quiet: Bool) throws -> Int32 {
    let lower = selector.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
    let dynamic = ["auto", "pro", "auto:pro", "trial", "auto:trial"].contains(lower)
    let accounts = try accountsForSelection(store, cached: !dynamic, staleAfter: 20)
    let pinned = try dynamic ? nil : AGYPoolSelector.selectAccount(selector: selector, from: accounts, modelHint: model).get()
    let cutoff = Int64(Date().timeIntervalSince1970) + 1800
    let expiring = accounts.filter { account in
        if let pinned { guard account.id == pinned.id else { return false } }
        else {
            guard account.isHealthyForUse, account.supportsModel(model) else { return false }
            if lower.hasSuffix("pro") && !account.isPaidNonTrial { return false }
            if lower.hasSuffix("trial") && !account.isTrialSubscription { return false }
        }
        return account.token.accessToken.isEmpty || account.token.normalizedExpiryTimestamp <= cutoff
    }
    _ = AGYPoolRefresh.collect(expiring, timeout: 6, isCancelled: cancelled) { account in
        try? await AGYPoolRefresh.refreshToken(account, store: store)
    }
    try checkCancellation()
    let log = try CLIPrivateLog(arguments: args, prefix: "openag-pool")
    defer { log.finish() }
    let child = PoolChild(log: log)
    let lease = try CLICredentialStore.withKeychainLock(timeout: 20, isCancelled: cancelled) {
        try PoolLease.launch(store: store, selector: selector, pinned: pinned, model: model, child: child, path: path, args: log.arguments)
    }
    let account = lease.selected
    let used = Int64(Date().timeIntervalSince1970)
    let code = child.supervise()
    do {
        try CLICredentialStore.withKeychainLock(timeout: code >= 128 ? 0.4 : 12, isCancelled: cancelled) {
            try lease.finish(store: store)
        }
    } catch {
        warn("post-exit credential check failed; verify active CLI login")
        if code >= 128 { return code }
        throw error
    }
    if code < 128 && !cancelled() {
        if let latest = try store.loadForCLI(isCancelled: cancelled).accounts.first(where: {
            $0.id == account.id && $0.email == account.email && $0.token == account.token
        }) {
            let result = try store.updateTokenChecked(accountId: latest.id, email: latest.email, token: latest.token,
                                                      lastUsed: used, expectedRefreshToken: latest.token.refreshToken,
                                                      expectedAccessToken: latest.token.accessToken)
            if code != 0 && result.committedTokenIDs.contains(account.id) {
                _ = AGYPoolRefresh.collect([latest], timeout: 3, isCancelled: cancelled) { account in
                    try? await AGYPoolRefresh.probe(account, store: store)
                }
            }
        }
    }
    if !quiet {
        let suffix = child.conversation.map { " conv=\($0)" } ?? ""
        fputs("[agy-pool] \(terminalSafe(account.email + suffix))\n", stderr)
    }
    return code
}

private func runMain() throws -> Int32 {
    installSignalForwarding()
    let cmd = CommandLine.arguments.dropFirst().first?.lowercased() ?? "help"
    let rest = Array(CommandLine.arguments.dropFirst(2))
    let store = makeAccountStore()
    switch cmd {
    case "-h", "--help", "help":
        print("""
        agy-pool — multi-account quota viewer & concurrent launcher for `agy`
        Usage:
          agy-pool ls [--cached|--refresh]          Compact quotas & model caps
          agy-pool pick [model] [--tier pro|trial]  Print best idle account email for model/tier
          agy-pool run <acct|auto|pro|trial> [-m <model>] [agy flags...] -p "<prompt>"
            acct: 1-based index, email/prefix (e.g. alice, work), auto, pro, or trial
            -m aliases: helium[-low|medium|high|xhigh], neon[-low|medium|high|xhigh], hydro, carbon, opus, sonnet
            Supports parallel multi-account sessions without changing global `agy` account.
        """)
    case "ls", "list", "status":
        let current = try CLICredentialStore.globalSnapshot(timeout: 10, isCancelled: cancelled).credential
        let accounts = try accountsForSelection(store, cached: rest.contains("--cached") || rest.contains("-c"),
                                                staleAfter: rest.contains("--refresh") || rest.contains("-r") ? 0 : 60)
        let email = accounts.first { $0.token.refreshToken == current?.refreshToken }?.email
        print(try AGYPoolFormatter.formatCompactTable(accounts: accounts, activeEmail: email, activeLeaseCounts: AGYPoolLeaseStore.activeCounts()))
    case "pick":
        var model: String?
        var selector = "auto"
        var cached = false
        var iter = rest.makeIterator()
        while let arg = iter.next() {
            if arg == "--cached" || arg == "-c" { cached = true }
            else if arg == "--tier" { selector = iter.next() ?? "" }
            else if arg.hasPrefix("--tier=") { selector = String(arg.dropFirst(7)) }
            else if !arg.hasPrefix("-") && model == nil { model = AGYPoolSelector.normalizeModelID(arg) }
        }
        let accounts = try accountsForSelection(store, cached: cached, staleAfter: 20)
        let acc = try AGYPoolSelector.selectAccount(selector: selector, from: accounts, modelHint: model,
                                                     activeLeaseCounts: AGYPoolLeaseStore.activeCounts()).get()
        let pct = acc.quota == nil ? "?" : "\(acc.effectiveQuotaPercentage(forModelHint: model))%"
        print("\(terminalSafe(acc.email)) \(AGYPoolFormatter.capabilityTag(for: acc)) \(pct)")
    case "run":
        guard let selector = rest.first, !selector.isEmpty else { warn("missing account selector"); return 2 }
        guard let path = resolveRealAgyPath() else { warn("real `agy` binary not found"); return 127 }
        let prepared = AGYPoolSelector.prepareAgyArguments(from: Array(rest.dropFirst()))
        return try runIsolatedAgy(path: path, selector: selector, store: store, model: prepared.modelHint,
                                  args: prepared.agyArgs, quiet: prepared.quietMeta)
    default:
        warn("unknown subcommand '\(cmd)' (use: ls, pick, run)"); return 2
    }
    return 0
}

do {
    let code = try runMain()
    exit(termination.readSignal().map { 128 + $0 } ?? code)
} catch {
    if let sig = termination.readSignal() { exit(128 + sig) }
    warn(error.localizedDescription)
    exit(1)
}
