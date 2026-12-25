import Darwin
import Foundation
import MachO
import OpenAGCore

// MARK: - Async-Signal-Safe Self-Pipes & Terminal Restore

private nonisolated(unsafe) var gOrigTermios = termios()
private nonisolated(unsafe) var gHasOrigTermios = false
private nonisolated(unsafe) var gWinchWriteFD: Int32 = -1
private nonisolated(unsafe) var gTermWriteFD: Int32 = -1
private nonisolated(unsafe) var gActiveChildPID: pid_t = -1

private func restoreTerminal() {
    if gHasOrigTermios {
        var orig = gOrigTermios
        _ = tcsetattr(STDIN_FILENO, TCSANOW, &orig)
    }
}

private func installSignalHandlers() {
    signal(SIGCHLD, SIG_DFL)
    signal(SIGWINCH) { _ in
        var b: UInt8 = 1
        if gWinchWriteFD >= 0 {
            _ = Darwin.write(gWinchWriteFD, &b, 1)
        }
    }
    let termHandler: @convention(c) (Int32) -> Void = { sig in
        var b = UInt8(truncatingIfNeeded: sig)
        if gTermWriteFD >= 0 {
            _ = Darwin.write(gTermWriteFD, &b, 1)
        }
    }
    signal(SIGTERM, termHandler)
    signal(SIGHUP, termHandler)
    signal(SIGPIPE, SIG_IGN)
}

// MARK: - Low-Level Helpers

private func writeAll(fd: Int32, bytes: UnsafeRawPointer, count: Int, maxWaitMs: Int = 1000) {
    var written = 0
    let deadline = Date().timeIntervalSince1970 + Double(maxWaitMs) / 1000.0
    while written < count {
        let n = Darwin.write(fd, bytes.advanced(by: written), count - written)
        if n > 0 {
            written += n
        } else if errno == EINTR {
            continue
        } else if errno == EAGAIN || errno == EWOULDBLOCK {
            let remainingMs = Int((deadline - Date().timeIntervalSince1970) * 1000.0)
            if remainingMs <= 0 { break }
            var pfd = pollfd(fd: fd, events: Int16(POLLOUT), revents: 0)
            let rc = poll(&pfd, 1, Int32(min(50, remainingMs)))
            if rc > 0 && (pfd.revents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0 {
                break
            }
        } else {
            break
        }
    }
}

private func writeStdout(_ string: String, maxWaitMs: Int = 500) {
    let data = Data(string.utf8)
    data.withUnsafeBytes { raw in
        if let base = raw.baseAddress {
            writeAll(fd: STDOUT_FILENO, bytes: base, count: data.count, maxWaitMs: maxWaitMs)
        }
    }
}

private func isProcessAlive(_ pid: pid_t) -> Bool {
    guard pid > 1 else { return false }
    if kill(pid, 0) == 0 { return true }
    return errno == EPERM
}

private func setNonBlocking(_ fd: Int32) {
    let flags = fcntl(fd, F_GETFL)
    if flags >= 0 {
        _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
    }
}

private func makeSelfPipe() -> (readFD: Int32, writeFD: Int32) {
    var fds: [Int32] = [-1, -1]
    guard pipe(&fds) == 0 else { return (-1, -1) }
    setNonBlocking(fds[0])
    setNonBlocking(fds[1])
    _ = fcntl(fds[0], F_SETFD, FD_CLOEXEC)
    _ = fcntl(fds[1], F_SETFD, FD_CLOEXEC)
    return (fds[0], fds[1])
}

private func drainPipe(_ fd: Int32) -> UInt8? {
    var last: UInt8? = nil
    var buf = [UInt8](repeating: 0, count: 64)
    while true {
        let n = Darwin.read(fd, &buf, buf.count)
        if n > 0 {
            last = buf[n - 1]
        } else {
            break
        }
    }
    return last
}

private func queryWindowSize() -> winsize {
    var ws = winsize(ws_row: 30, ws_col: 120, ws_xpixel: 0, ws_ypixel: 0)
    _ = ioctl(STDIN_FILENO, TIOCGWINSZ, &ws)
    if ws.ws_row == 0 { ws.ws_row = 30 }
    if ws.ws_col == 0 { ws.ws_col = 120 }
    return ws
}

private func resolveRealAgyPath() -> String? {
    let fm = FileManager.default
    var bufSize: UInt32 = UInt32(PATH_MAX)
    var execBuf = [CChar](repeating: 0, count: Int(bufSize))
    let rawSelfPath: String
    if _NSGetExecutablePath(&execBuf, &bufSize) == 0 {
        let len = strnlen(execBuf, execBuf.count)
        let bytes = execBuf.prefix(len).map { UInt8(bitPattern: $0) }
        rawSelfPath = String(decoding: bytes, as: UTF8.self)
    } else {
        rawSelfPath = CommandLine.arguments[0]
    }
    let selfPath = URL(fileURLWithPath: rawSelfPath).resolvingSymlinksInPath().path

    func validCandidate(_ path: String?) -> String? {
        guard let path, !path.isEmpty, fm.isExecutableFile(atPath: path) else { return nil }
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().path
        if resolved == selfPath { return nil }
        return path
    }

    if let envPath = validCandidate(ProcessInfo.processInfo.environment["OPENAG_AGY_PATH"]) {
        return envPath
    }
    if let discovered = validCandidate(SystemOps.discoverPath(for: .agy, customPath: nil)) {
        return discovered
    }
    let fallbacks = [
        fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/agy").path,
        "/opt/homebrew/bin/agy",
        "/usr/local/bin/agy"
    ]
    for p in fallbacks {
        if let ok = validCandidate(p) { return ok }
    }
    return nil
}

private func execPassthrough(realAgyPath: String, args: [String]) -> Never {
    var cArgs: [UnsafeMutablePointer<CChar>?] = [strdup(realAgyPath)]
    for a in args {
        cArgs.append(strdup(a))
    }
    cArgs.append(nil)
    execv(realAgyPath, &cArgs)
    let err = String(cString: strerror(errno))
    fputs("agy-pty: failed to exec \(realAgyPath): \(err)\n", stderr)
    exit(127)
}

// MARK: - Rotation Engine (Async Quota Probe + Account Switch)

private struct RotationOutcome: Sendable {
    let previousEmail: String?
    let nextAccount: ManagedAccount
    let quotaPercent: Int
}

private func makeAccountStore() -> AccountStore {
    if let custom = ProcessInfo.processInfo.environment["OPENAG_ACCOUNTS_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines),
       !custom.isEmpty {
        return AccountStore(fileURL: URL(fileURLWithPath: custom))
    }
    return AccountStore()
}

private func pickAndSwitchNextAccount(
    currentRefreshToken: String?,
    currentEmail: String? = nil,
    failedModel: String?,
    exhaustedIds: Set<String>,
    homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
    usesGlobalCredentials: Bool = true
) -> (outcome: RotationOutcome?, errorMessage: String?) {
    let store = makeAccountStore()
    let allAccounts = store.load().accounts
    let currentAccount = currentRefreshToken.flatMap { rt in
        allAccounts.first(where: { $0.token.refreshToken == rt })
    } ?? currentEmail.flatMap { em in
        allAccounts.first(where: { $0.email.caseInsensitiveCompare(em) == .orderedSame })
    }

    var excluded = exhaustedIds
    if let cur = currentAccount {
        excluded.insert(cur.id)
    }

    let failedLower = failedModel?.lowercased() ?? ""
    let requiresPaidModel = failedLower.contains("neon") || failedLower.contains("carbon")
        || failedLower.contains("claude") || failedLower.contains("opus")
        || failedLower.contains("sonnet") || failedLower.contains("orchestrator")

    // Filter to enabled, non-revoked, non-exhausted accounts. Defer strict `supportsModel` filtering until
    // AFTER live quota refresh so paid accounts whose exhausted models were temporarily omitted from `models[]`
    // are still refreshed and considered once their quota recovers.
    let preliminary = allAccounts.filter { acc in
        guard !acc.isDisabled else { return false }
        guard !acc.token.refreshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        guard acc.quota?.isForbidden != true, acc.quota?.needsVerification != true else { return false }
        guard !excluded.contains(acc.id) else { return false }
        if let rt = currentRefreshToken, !rt.isEmpty, acc.token.refreshToken == rt { return false }
        if let em = currentEmail, !em.isEmpty, acc.email.caseInsensitiveCompare(em) == .orderedSame { return false }
        if requiresPaidModel && (acc.isTrialSubscription || acc.normalizedTier == "FREE") {
            return acc.supportsModel(failedModel)
        }
        return true
    }

    guard !preliminary.isEmpty else {
        return (nil, "no other healthy enabled accounts available in Open AGManager pool")
    }

    // Refresh quotas in parallel for candidates (strictly read-only metadata, 6s budget)
    let refreshed = AGYPoolRefresh.collect(preliminary, timeout: 6, refresh: fetchFreshQuotaReadOnly)
    let freshCandidates: [ManagedAccount]
    if !refreshed.isEmpty, let merged = try? store.mergeExisting(refreshed) {
        let candidateIds = Set(preliminary.map(\.id))
        freshCandidates = merged.accounts.filter { candidateIds.contains($0.id) }
    } else {
        let byId = Dictionary(refreshed.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
        freshCandidates = preliminary.map { byId[$0.id] ?? $0 }
    }

    let ranked = AccountRotation.rankedHealthyAccounts(freshCandidates, modelHint: failedModel)
    let chosen = AccountRotation.pickBestReplacement(from: ranked, modelHint: failedModel)

    guard var target = chosen else {
        return (nil, "all other enabled accounts currently have 0% remaining quota")
    }

    // Refresh target's access token if expired so agy starts cleanly
    if target.token.isExpiredOrExpiringSoon {
        let updated = AGYPoolRefresh.collect([target], timeout: 5) { account in
            guard let token = try? await GoogleAPIClient.refreshAccessToken(refreshToken: account.token.refreshToken) else { return nil }
            var copy = account
            copy.token = token
            return copy
        }
        if let fresh = updated.first { target = fresh }
    }

    target.lastUsed = Int64(Date().timeIntervalSince1970)
    do {
        if usesGlobalCredentials {
            try CLICredentialStore.switchActiveCLIAccount(target, homeDirectory: homeDirectory)
            CLIShellWrapperInstaller.postAccountChangedNotification()
        } else {
            try CLICredentialStore.syncLocalFiles(account: target, homeDirectory: homeDirectory)
        }
        _ = try? store.updateToken(
            accountId: target.id,
            email: target.email,
            token: target.token,
            lastUsed: target.lastUsed
        )
        let pct = target.effectiveQuotaPercentage(forModelHint: failedModel)
        return (RotationOutcome(previousEmail: currentAccount?.email, nextAccount: target, quotaPercent: pct), nil)
    } catch {
        return (nil, error.localizedDescription)
    }
}

private func cleanupOrphanTempLogs() {
    let tmpDir = FileManager.default.temporaryDirectory
    guard let items = try? FileManager.default.contentsOfDirectory(at: tmpDir, includingPropertiesForKeys: nil, options: [.skipsHiddenFiles]) else {
        return
    }
    let myPid = getpid()
    for url in items {
        let name = url.lastPathComponent
        guard name.hasPrefix("openag-agy-"), name.hasSuffix(".log") else { continue }
        let stem = name.dropFirst("openag-agy-".count).dropLast(".log".count)
        guard let dash = stem.firstIndex(of: "-"),
              let pidVal = Int32(stem[..<dash]),
              pidVal > 1, pidVal != myPid else { continue }
        if !isProcessAlive(pid_t(pidVal)) {
            try? FileManager.default.removeItem(at: url)
        }
    }
}

/// Verifies an uncorroborated PTY-only quota/verification trigger against live current-account quota
/// so redrawn history, pasted text, or code containing error strings can NEVER swap a healthy account.
private func verifyPTYTriggerAgainstLiveQuota(
    currentRefreshToken: String?,
    currentEmail: String?,
    trigger: CLIAutoRotateTrigger,
    failedModel: String?
) -> Bool {
    let store = makeAccountStore()
    let accounts = store.load().accounts
    let currentAcc = currentRefreshToken.flatMap { rt in
        rt.isEmpty ? nil : accounts.first(where: { $0.token.refreshToken == rt })
    } ?? currentEmail.flatMap { em in
        em.isEmpty ? nil : accounts.first(where: { $0.email.caseInsensitiveCompare(em) == .orderedSame })
    }
    guard let currentAcc else { return false }

    // Do not guess on PTY-only text if the live check failed or timed out.
    guard let fresh = AGYPoolRefresh.collect([currentAcc], timeout: 5, refresh: fetchFreshQuotaReadOnly).first else { return false }
    _ = try? store.mergeExisting([fresh])

    switch trigger {
    case .verificationRequired:
        return fresh.quota?.needsVerification == true || fresh.quota?.isForbidden == true
    case .quotaExhausted:
        if fresh.quota?.isForbidden == true || fresh.quota?.needsVerification == true {
            return true
        }
        // Only corroborate if the active model family's real remaining quota is actually depleted (<= 5%).
        // When `failedModel` is unknown, corroborate if ANY quota group (e.g. Claude/3P) is depleted <= 5%.
        if fresh.effectiveQuotaPercentage(forModelHint: failedModel) <= 5 {
            return true
        }
        if failedModel == nil, let groups = fresh.quota?.quotaGroups, !groups.isEmpty {
            let now = Date()
            return groups.contains { g in
                g.buckets.contains { $0.effectivePercentage(now: now) <= 5 }
            }
        }
        return false
    }
}

private func fetchFreshQuotaReadOnly(_ account: ManagedAccount) async -> ManagedAccount? {
    var acc = account
    do {
        var token = acc.token
        if token.isExpiredOrExpiringSoon {
            token = try await GoogleAPIClient.refreshAccessToken(refreshToken: token.refreshToken)
            acc.token = token
        }
        let quota: AccountQuota
        do {
            quota = try await GoogleAPIClient.fetchQuota(accessToken: token.accessToken, preserving: acc.quota)
        } catch GoogleAPIError.unauthorized {
            token = try await GoogleAPIClient.refreshAccessToken(refreshToken: token.refreshToken)
            acc.token = token
            quota = try await GoogleAPIClient.fetchQuota(accessToken: token.accessToken, preserving: acc.quota)
        }
        var mergedQuota = quota
        if mergedQuota.subscriptionTier == nil {
            mergedQuota.subscriptionTier = acc.quota?.subscriptionTier
            mergedQuota.tierDisplayName = acc.quota?.tierDisplayName
            mergedQuota.isTrial = acc.quota?.isTrial
        }
        acc.quota = mergedQuota
        acc.lastError = (mergedQuota.isForbidden && !mergedQuota.needsVerification)
            ? (mergedQuota.forbiddenReason ?? "Forbidden (403)")
            : nil
        return acc
    } catch {
        // Keep existing cached quota on transient network errors during rotation check.
        return nil
    }
}

// MARK: - PTY Child Spawner & Graceful Termination

private struct SpawnedChild {
    let pid: pid_t
    let masterFD: Int32
}

private func spawnInPTY(executablePath: String, args: [String]) -> SpawnedChild? {
    var masterFD: Int32 = -1
    var slaveFD: Int32 = -1
    var ws = queryWindowSize()
    guard openpty(&masterFD, &slaveFD, nil, nil, &ws) == 0 else {
        return nil
    }
    guard let cSlaveName = ptsname(masterFD) else {
        close(masterFD)
        close(slaveFD)
        return nil
    }
    let slavePath = String(cString: cSlaveName)
    _ = fcntl(masterFD, F_SETFD, FD_CLOEXEC)
    _ = fcntl(slaveFD, F_SETFD, FD_CLOEXEC)
    setNonBlocking(masterFD)

    var actions: posix_spawn_file_actions_t?
    posix_spawn_file_actions_init(&actions)
    posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, slavePath, O_RDWR, 0)
    posix_spawn_file_actions_adddup2(&actions, STDIN_FILENO, STDOUT_FILENO)
    posix_spawn_file_actions_adddup2(&actions, STDIN_FILENO, STDERR_FILENO)

    var attr: posix_spawnattr_t?
    posix_spawnattr_init(&attr)
    var defaultSignals = sigset_t()
    sigemptyset(&defaultSignals)
    sigaddset(&defaultSignals, SIGPIPE)
    posix_spawnattr_setsigdefault(&attr, &defaultSignals)
    posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID | POSIX_SPAWN_SETSIGDEF))

    var cArgs: [UnsafeMutablePointer<CChar>?] = [strdup(executablePath)]
    for a in args {
        cArgs.append(strdup(a))
    }
    cArgs.append(nil)

    var pid: pid_t = -1
    let rc = posix_spawn(&pid, executablePath, &actions, &attr, &cArgs, environ)
    posix_spawn_file_actions_destroy(&actions)
    posix_spawnattr_destroy(&attr)
    for ptr in cArgs {
        if let ptr { free(ptr) }
    }
    close(slaveFD)

    guard rc == 0, pid > 0 else {
        close(masterFD)
        return nil
    }
    gActiveChildPID = pid
    return SpawnedChild(pid: pid, masterFD: masterFD)
}

/// Gracefully stops child `agy` so it flushes SQLite WAL and cleans up its TUI state & workers before resume.
/// Keep the session leader unreaped until the last group signal. Never reuse historical descendant PIDs.
private func stopChildGracefully(_ child: SpawnedChild, flushStdout: Bool = true) {

    // Send SIGTERM to the child's process group (and pid) so agy runs its graceful shutdown + WAL checkpoint
    _ = kill(-child.pid, SIGTERM)
    _ = kill(child.pid, SIGTERM)

    let deadline = Date().timeIntervalSince1970 + 3.0
    var ownsChild = true
    var buf = [UInt8](repeating: 0, count: 4096)

    while Date().timeIntervalSince1970 < deadline {
        // Drain any remaining terminal cleanup bytes from child (strictly time-bounded so we never hang!)
        var pfd = pollfd(fd: child.masterFD, events: Int16(POLLIN), revents: 0)
        if poll(&pfd, 1, 50) > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
            let n = Darwin.read(child.masterFD, &buf, buf.count)
            if n > 0 && flushStdout {
                writeAll(fd: STDOUT_FILENO, bytes: buf, count: n, maxWaitMs: 60)
            }
        }
        var info = siginfo_t()
        let rc = waitid(P_PID, id_t(child.pid), &info, WNOHANG | WNOWAIT | WEXITED)
        if rc < 0 && errno == ECHILD { ownsChild = false; break }
        if rc == 0 && info.si_pid == child.pid { break }
    }

    if ownsChild {
        _ = kill(-child.pid, SIGKILL)
        _ = kill(child.pid, SIGKILL)
        while waitpid(child.pid, nil, 0) < 0 && errno == EINTR {}
    }

    close(child.masterFD)
    gActiveChildPID = -1
    if flushStdout {
        // Reset mouse tracking, bracketed paste, alternate screen if stuck, and show cursor
        writeStdout("\u{1B}[?1000l\u{1B}[?1002l\u{1B}[?1003l\u{1B}[?1006l\u{1B}[?2004l\u{1B}[?1049l\u{1B}[?25h\u{1B}[0m", maxWaitMs: 120)
    }
}

// MARK: - Wrapper Management Subcommands

private func handleWrapperManagementFlag(_ arg: String) -> Int32? {
    switch arg {
    case "--wrapper-status":
        let realAgy = resolveRealAgyPath() ?? "not found"
        let installed = CLIShellWrapperInstaller.isShellIntegrationInstalled()
        let accounts = AccountStore().load().accounts
        let healthy = accounts.filter(\.isHealthyForUse).count
        let active = CLICredentialStore.readCurrentCLICredentials().flatMap { snap in
            accounts.first(where: { $0.token.refreshToken == snap.refreshToken })?.email
        } ?? "unknown"
        print("Open AGManager Auto-Rotate PTY Wrapper")
        print("  Helper:       \(CommandLine.arguments[0])")
        print("  Real agy:     \(realAgy)")
        print("  Shell hook:   \(installed ? "installed (\(CLIShellWrapperInstaller.defaultRCFile.path))" : "not installed")")
        print("  Active CLI:   \(active)")
        print("  Pool health:  \(healthy)/\(accounts.count) healthy enabled account(s)")
        return 0
    case "--wrapper-install":
        let helper = FileManager.default.isExecutableFile(atPath: CLIShellWrapperInstaller.defaultHelperPath)
            ? CLIShellWrapperInstaller.defaultHelperPath
            : URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().path
        do {
            try CLIShellWrapperInstaller.install(helperPath: helper)
            print("Installed Open AGManager Auto-Rotate wrapper in \(CLIShellWrapperInstaller.defaultRCFile.path) and ~/.local/bin/agy-auto")
            print("Restart your terminal or run: source \(CLIShellWrapperInstaller.defaultRCFile.path)")
            return 0
        } catch {
            fputs("Install failed: \(error.localizedDescription)\n", stderr)
            return 1
        }
    case "--wrapper-uninstall":
        do {
            try CLIShellWrapperInstaller.uninstall()
            print("Removed Open AGManager Auto-Rotate wrapper from \(CLIShellWrapperInstaller.defaultRCFile.path) and ~/.local/bin/agy-auto")
            return 0
        } catch {
            fputs("Uninstall failed: \(error.localizedDescription)\n", stderr)
            return 1
        }
    default:
        return nil
    }
}

// MARK: - Main PTY Supervisor Loop

private func runMain() -> Int32 {
    let userArgs = Array(CommandLine.arguments.dropFirst())
    if userArgs.count == 1, let code = handleWrapperManagementFlag(userArgs[0]) {
        return code
    }

    guard let realAgyPath = resolveRealAgyPath() else {
        fputs("agy-pty: could not find real `agy` binary (expected ~/.local/bin/agy)\n", stderr)
        return 127
    }

    let isTTY = (isatty(STDIN_FILENO) == 1) && (isatty(STDOUT_FILENO) == 1)
    if CLIWrapperArgBuilder.shouldPassthrough(args: userArgs, isTTY: isTTY) {
        execPassthrough(realAgyPath: realAgyPath, args: userArgs)
    }

    // Put outer terminal into raw mode & install signal handlers
    if tcgetattr(STDIN_FILENO, &gOrigTermios) == 0 {
        gHasOrigTermios = true
        atexit { restoreTerminal() }
        var raw = gOrigTermios
        cfmakeraw(&raw)
        _ = tcsetattr(STDIN_FILENO, TCSANOW, &raw)
    }
    defer { restoreTerminal() }

    let winchPipe = makeSelfPipe()
    let termPipe = makeSelfPipe()
    gWinchWriteFD = winchPipe.writeFD
    gTermWriteFD = termPipe.writeFD
    installSignalHandlers()

    let env = ProcessInfo.processInfo.environment
    let effectiveHomeURL: URL = {
        if let h = env["HOME"]?.trimmingCharacters(in: .whitespacesAndNewlines), !h.isEmpty {
            return URL(fileURLWithPath: h, isDirectory: true)
        }
        return FileManager.default.homeDirectoryForCurrentUser
    }()
    let cwd = FileManager.default.currentDirectoryPath
    let convDir = effectiveHomeURL.appendingPathComponent(".gemini/antigravity-cli/conversations", isDirectory: true)
    let credURL = effectiveHomeURL.appendingPathComponent(".gemini/antigravity-cli/antigravity-oauth-token")

    func credentialFileFingerprint() -> String {
        var st = stat()
        guard stat(credURL.path, &st) == 0 else { return "" }
        return "\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec):\(st.st_size):\(st.st_ino)"
    }

    let initialModelEffort = CLIWrapperArgBuilder.extractModelAndEffort(from: userArgs)
    var activeSessionModel: String? = initialModelEffort.model
    var activeSessionEffort: String? = initialModelEffort.effort
    var activeSessionMode: String? = CLIWrapperArgBuilder.extractMode(from: userArgs)
    var trackedConversationId = CLIWrapperArgBuilder.extractExplicitConversationId(from: userArgs)
    var currentArgs = userArgs
    var sessionRefreshToken: String?
    var sessionAccountEmail: String?
    var lastCredFingerprint = ""
    let usesGlobalCredentials = effectiveHomeURL.standardizedFileURL.path == FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path

    func withCredentialSnapshot<T>(_ body: (CLICredentialSnapshot?) -> T) throws -> T {
        guard usesGlobalCredentials else {
            return body(CLICredentialStore.readLocalFileCredentials(homeDirectory: effectiveHomeURL))
        }
        return try CLICredentialStore.withKeychainLock {
            body(CLICredentialStore.readCurrentCLICredentialsLocked(homeDirectory: effectiveHomeURL))
        }
    }

    cleanupOrphanTempLogs()

    // Per-process `agy --log-file` monitoring (isolates root conversation UUID, OAuth email, `/model`, and
    // `Shift+Tab` mode per terminal window — prevents multi-terminal cross-talk and subagent DB hijacking).
    let userLogFilePath = CLIWrapperArgBuilder.extractLogFilePath(from: userArgs)
    let isCustomAgyOverride = !(env["OPENAG_AGY_PATH"] ?? "").isEmpty
    let logMonitorAllowed = (env["OPENAG_DISABLE_LOG_MONITOR"] != "1")
        && (!isCustomAgyOverride || env["OPENAG_ENABLE_LOG_MONITOR"] == "1" || userLogFilePath != nil)
    var activeTempLogPath: String? = nil
    defer {
        if let p = activeTempLogPath {
            try? FileManager.default.removeItem(atPath: p)
        }
    }

    // Exhausted account cooldown tracking, seen PTY Error IDs, & anti-loop rate limiter
    var exhaustedExpiry: [String: TimeInterval] = [:]
    var seenPTYErrorIds: Set<String> = []
    var rotationTimestamps: [TimeInterval] = []
    var lastAutoRotateAt: TimeInterval = 0
    var lastAutoRotatedAccountId: String? = nil
    var lastAllExhaustedNoticeAt: TimeInterval = 0
    let autoContinueDisabled = env["OPENAG_NO_AUTO_CONTINUE"] == "1"
    var spawnGeneration = 0

    while true {
        spawnGeneration += 1
        var spawnStart = Date().timeIntervalSince1970
        let baselineMtimes = CLIConversationMonitor.snapshotMtimes(in: convDir)
        var lastGenFingerprint = ""
        var lastHandledGenIdx = -1

        // Clean up any previous private temp log file and configure per-spawn log tailer
        if let prevTemp = activeTempLogPath {
            try? FileManager.default.removeItem(atPath: prevTemp)
            activeTempLogPath = nil
        }

        var spawnArgs = currentArgs
        var logTailer: CLILogFileTailer? = nil
        if logMonitorAllowed {
            if let userLog = userLogFilePath {
                logTailer = CLILogFileTailer(url: URL(fileURLWithPath: userLog), startAtEnd: true)
            } else {
                let tmpURL = FileManager.default.temporaryDirectory
                    .appendingPathComponent("openag-agy-\(getpid())-\(spawnGeneration).log")
                try? FileManager.default.removeItem(at: tmpURL)
                FileManager.default.createFile(
                    atPath: tmpURL.path,
                    contents: nil,
                    attributes: [.posixPermissions: 0o600]
                )
                activeTempLogPath = tmpURL.path
                if CLIWrapperArgBuilder.extractLogFilePath(from: spawnArgs) == nil {
                    spawnArgs.insert(contentsOf: ["--log-file", tmpURL.path], at: 0)
                }
                logTailer = CLILogFileTailer(url: tmpURL, startAtEnd: false)
            }
        }
        let hasInteractivePromptInSpawn = CLIWrapperArgBuilder.hasPromptFlag(currentArgs)

        // If resuming an existing conversation, record its current highest gen_metadata idx
        // so old historical errors from prior turns never re-trigger rotation, and capture
        // its last model/effort if none was set yet.
        if let convId = trackedConversationId {
            let dbURL = convDir.appendingPathComponent("\(convId).db")
            if let existing = CLIConversationMonitor.latestGenRow(in: dbURL) {
                lastHandledGenIdx = existing.rowIdx
                if activeSessionModel == nil, let m = existing.model {
                    activeSessionModel = m
                    activeSessionEffort = existing.effort
                }
            }
            lastGenFingerprint = CLIConversationMonitor.fileFingerprint(forDB: dbURL)
        }

        let launched: SpawnedChild?
        do {
            launched = try withCredentialSnapshot { snapshot -> SpawnedChild? in
                sessionRefreshToken = snapshot?.refreshToken
                sessionAccountEmail = sessionRefreshToken.flatMap { rt in
                    makeAccountStore().load().accounts.first(where: { $0.token.refreshToken == rt })?.email
                } ?? snapshot?.email
                lastCredFingerprint = credentialFileFingerprint()
                // Keep pool staging out of agy's startup read, not just the wrapper's own snapshot.
                // A separate cursor leaves conversation and turn events for the main monitor.
                let authLog = logTailer.map { CLILogFileTailer(url: $0.url, startAtEnd: true) }
                spawnStart = Date().timeIntervalSince1970
                guard let child = spawnInPTY(executablePath: realAgyPath, args: spawnArgs) else { return nil }
                if usesGlobalCredentials {
                    let deadline = DispatchTime.now() + (authLog == nil ? 0.35 : 1.0)
                    var pfd = pollfd(fd: termPipe.readFD, events: Int16(POLLIN), revents: 0)
                    while DispatchTime.now() < deadline && authLog?.poll()?.authenticatedEmail == nil {
                        if poll(&pfd, 1, 20) != 0 { break }
                    }
                }
                return child
            }
        } catch {
            fputs("agy-pty: failed to lock CLI credentials\n", stderr)
            return 1
        }
        guard let child = launched else {
            restoreTerminal()
            fputs("agy-pty: failed to launch \(realAgyPath) in PTY\n", stderr)
            return 1
        }

        var utf8Decoder = UTF8ChunkAccumulator()
        var ansiStripper = ANSIStreamStripper()
        var ptyOutputTail = ""
        // Suppress secondary PTY scanning during initial startup/resume history replay (3.5s) AND
        // after any terminal resize (SIGWINCH), TUI RerenderAll, `/resume`, `/rewind`, or cancel.
        var ptySuppressUntil: TimeInterval = spawnStart + 3.5
        var userHasTypedInSession = false
        var userHasTypedEnter = false
        var hasActiveTurn = hasInteractivePromptInSpawn
        var logReportedModel = false
        var pendingPTYTrigger: (match: CLIQuotaErrorClassifier.PTYQuotaMatch, detectedAt: TimeInterval)? = nil
        var lastMonitorCheck = spawnStart
        var finalExitCode: Int32 = 0
        var shouldRespawn = false

        func suppressPTYDetection(for seconds: TimeInterval, now: TimeInterval = Date().timeIntervalSince1970) {
            ptyOutputTail = ""
            pendingPTYTrigger = nil
            ansiStripper.reset()
            ptySuppressUntil = max(ptySuppressUntil, now + seconds)
        }

        func rebaselineCurrentConversationDB() {
            guard let convId = trackedConversationId else { return }
            let dbURL = convDir.appendingPathComponent("\(convId).db")
            if let existing = CLIConversationMonitor.latestGenRow(in: dbURL) {
                lastHandledGenIdx = existing.rowIdx
            } else {
                lastHandledGenIdx = -1
            }
            lastGenFingerprint = CLIConversationMonitor.fileFingerprint(forDB: dbURL)
        }

        func adoptConversationId(_ newId: String, fromLog: Bool, sentUserMessageInChunk: Bool = false) {
            guard newId != trackedConversationId else { return }
            trackedConversationId = newId
            let dbURL = convDir.appendingPathComponent("\(newId).db")
            let prevMtime = baselineMtimes[newId]
            let currentMtime = CLIConversationMonitor.latestMtime(forDB: dbURL)
            let canHaveNewTurn = userHasTypedEnter || hasInteractivePromptInSpawn || sentUserMessageInChunk

            // Whenever adopting a conversation DB that ALREADY existed before this spawn (e.g. `agy -c`,
            // `agy -c -i ...`, or `/resume` inside TUI), baseline `lastHandledGenIdx` if the latest row
            // predates this spawn or no new turn has written a fresh generation row yet — so historical
            // 429/403 rows from prior sessions can NEVER false-trigger rotation!
            if prevMtime != nil {
                let existing = CLIConversationMonitor.latestGenRow(in: dbURL)
                let existingIsHistorical: Bool = {
                    if let ts = existing?.timestamp, ts < Int64(spawnStart) - 2 {
                        return true
                    }
                    return !canHaveNewTurn || currentMtime <= (prevMtime ?? 0) + 0.001 || (fromLog && !sentUserMessageInChunk)
                }()
                if existingIsHistorical {
                    if let existing {
                        lastHandledGenIdx = existing.rowIdx
                        if activeSessionModel == nil, let m = existing.model {
                            activeSessionModel = m
                            activeSessionEffort = existing.effort
                        }
                    } else {
                        lastHandledGenIdx = -1
                    }
                    lastGenFingerprint = CLIConversationMonitor.fileFingerprint(forDB: dbURL)
                    suppressPTYDetection(for: 3.0)
                    return
                }
            }
            lastHandledGenIdx = -1
            lastGenFingerprint = ""
        }

        var ioBuf = [UInt8](repeating: 0, count: 8192)
        var pollfds = [
            pollfd(fd: STDIN_FILENO, events: Int16(POLLIN), revents: 0),
            pollfd(fd: child.masterFD, events: Int16(POLLIN), revents: 0),
            pollfd(fd: winchPipe.readFD, events: Int16(POLLIN), revents: 0),
            pollfd(fd: termPipe.readFD, events: Int16(POLLIN), revents: 0)
        ]

        childLoop: while true {
            for i in 0..<pollfds.count { pollfds[i].revents = 0 }
            let ready = poll(&pollfds, nfds_t(pollfds.count), 350)

            // 1. Terminal resize forwarding — suppress PTY output scanning while TUI redraws history!
            if ready > 0 && (pollfds[2].revents & Int16(POLLIN)) != 0 {
                _ = drainPipe(winchPipe.readFD)
                suppressPTYDetection(for: 2.5)
                var ws = queryWindowSize()
                _ = ioctl(child.masterFD, TIOCSWINSZ, &ws)
                _ = kill(-child.pid, SIGWINCH)
            }

            // 2. External termination signal (SIGTERM / SIGHUP)
            if ready > 0 && (pollfds[3].revents & Int16(POLLIN)) != 0 {
                let sig = drainPipe(termPipe.readFD) ?? UInt8(SIGTERM)
                stopChildGracefully(child, flushStdout: false)
                return 128 + Int32(sig)
            }

            // 3. Handle outer terminal close (STDIN POLLHUP/ERR/EOF) & forward STDIN -> PTY master
            if ready > 0 && (pollfds[0].revents & Int16(POLLHUP | POLLERR | POLLNVAL)) != 0 && (pollfds[0].revents & Int16(POLLIN)) == 0 {
                stopChildGracefully(child, flushStdout: false)
                return 0
            }
            if ready > 0 && (pollfds[0].revents & Int16(POLLIN)) != 0 {
                let n = Darwin.read(STDIN_FILENO, &ioBuf, ioBuf.count)
                if n > 0 {
                    let inputClass = CLIInputClassifier.classify(ioBuf[0..<n])
                    if inputClass.hasRealKeystroke {
                        userHasTypedInSession = true
                    }
                    if inputClass.hasEnterKey {
                        userHasTypedEnter = true
                        if logTailer == nil {
                            hasActiveTurn = true
                        }
                    }
                    writeAll(fd: child.masterFD, bytes: ioBuf, count: n, maxWaitMs: 500)
                } else if n == 0 {
                    stopChildGracefully(child, flushStdout: false)
                    return 0
                }
            }

            // 4. Forward PTY master -> STDOUT + live status bar model/effort + secondary quota detector
            if ready > 0 && (pollfds[1].revents & Int16(POLLIN)) != 0 {
                let n = Darwin.read(child.masterFD, &ioBuf, ioBuf.count)
                if n > 0 {
                    writeAll(fd: STDOUT_FILENO, bytes: ioBuf, count: n, maxWaitMs: 1000)
                    let chunk = utf8Decoder.decode(ioBuf[0..<n])
                    if !chunk.isEmpty {
                        let clean = ansiStripper.strip(chunk)
                        if !clean.isEmpty {
                            let nowRead = Date().timeIntervalSince1970
                            // Catch mid-session `/model` switches directly from agy's status line,
                            // without letting a broken/Trial account's silent startup fallback or
                            // a resize redraw overwrite an authoritative model selection.
                            if !logReportedModel && nowRead >= ptySuppressUntil
                                && (activeSessionModel == nil || userHasTypedInSession),
                               let statusME = CLIQuotaErrorClassifier.parseTUIStatusBarModelAndEffort(from: clean) {
                                activeSessionModel = statusME.model
                                activeSessionEffort = statusME.effort
                            }
                            if nowRead >= ptySuppressUntil && hasActiveTurn {
                                ptyOutputTail.append(clean)
                                if ptyOutputTail.count > 4096 {
                                    ptyOutputTail = String(ptyOutputTail.suffix(2048))
                                }
                                if pendingPTYTrigger == nil,
                                   let match = CLIQuotaErrorClassifier.classifyPTYOutputDetailed(ptyOutputTail) {
                                    if let eid = match.errorId, seenPTYErrorIds.contains(eid) {
                                        // Already handled this exact Error ID earlier
                                        ptyOutputTail = ""
                                    } else {
                                        pendingPTYTrigger = (match, nowRead)
                                    }
                                } else if let existingPending = pendingPTYTrigger, existingPending.match.errorId == nil,
                                          let updated = CLIQuotaErrorClassifier.classifyPTYOutputDetailed(ptyOutputTail),
                                          let eid = updated.errorId {
                                    if seenPTYErrorIds.contains(eid) {
                                        pendingPTYTrigger = nil
                                        ptyOutputTail = ""
                                    } else {
                                        pendingPTYTrigger = (updated, existingPending.detectedAt)
                                    }
                                }
                            }
                        }
                    }
                } else if n == 0 {
                    // Child closed PTY
                    var status: Int32 = 0
                    while waitpid(child.pid, &status, 0) < 0 && errno == EINTR {}
                    close(child.masterFD)
                    gActiveChildPID = -1
                    finalExitCode = (status & 0x7F) == 0 ? ((status >> 8) & 0xFF) : (128 + (status & 0x7F))
                    break childLoop
                }
            }

            // Check if child exited (POLLHUP)
            if ready > 0 && (pollfds[1].revents & Int16(POLLHUP)) != 0 {
                while true {
                    let n = Darwin.read(child.masterFD, &ioBuf, ioBuf.count)
                    if n > 0 {
                        writeAll(fd: STDOUT_FILENO, bytes: ioBuf, count: n, maxWaitMs: 120)
                    } else {
                        break
                    }
                }
                var status: Int32 = 0
                while waitpid(child.pid, &status, 0) < 0 && errno == EINTR {}
                close(child.masterFD)
                gActiveChildPID = -1
                finalExitCode = (status & 0x7F) == 0 ? ((status >> 8) & 0xFF) : (128 + (status & 0x7F))
                break childLoop
            }

            // 5. Periodic monitor tick (~350ms): per-process log, conversation ID, SQLite gen_metadata error, external tray switch
            let now = Date().timeIntervalSince1970
            if now - lastMonitorCheck >= 0.35 {
                lastMonitorCheck = now

                // Reap child if already exited
                var status: Int32 = 0
                let w = waitpid(child.pid, &status, WNOHANG)
                if w == child.pid {
                    while true {
                        let n = Darwin.read(child.masterFD, &ioBuf, ioBuf.count)
                        if n > 0 { writeAll(fd: STDOUT_FILENO, bytes: ioBuf, count: n, maxWaitMs: 120) } else { break }
                    }
                    close(child.masterFD)
                    gActiveChildPID = -1
                    finalExitCode = (status & 0x7F) == 0 ? ((status >> 8) & 0xFF) : (128 + (status & 0x7F))
                    break childLoop
                }

                // 5a. Poll per-process `agy --log-file` for authoritative root conversation ID,
                // real OAuth account, live `/model` overrides, `Shift+Tab` mode, active turns, and redraws.
                if let signals = logTailer?.poll() {
                    if let conv = signals.conversationId {
                        let switched = (conv != trackedConversationId)
                        adoptConversationId(conv, fromLog: true, sentUserMessageInChunk: signals.didSendUserMessage)
                        if switched && !signals.didSendUserMessage && !signals.resumedActiveCascade {
                            hasActiveTurn = false
                        }
                    }
                    if signals.didRedraw {
                        suppressPTYDetection(for: 2.0, now: now)
                    }
                    if signals.didCancelOrRewind {
                        hasActiveTurn = false
                        suppressPTYDetection(for: 2.0, now: now)
                        rebaselineCurrentConversationDB()
                    }
                    if signals.didSendUserMessage || signals.resumedActiveCascade {
                        hasActiveTurn = true
                    }
                    if let authEmail = signals.authenticatedEmail {
                        let emailChanged = sessionAccountEmail?.caseInsensitiveCompare(authEmail) != .orderedSame
                        if emailChanged || sessionRefreshToken == nil {
                            if let matchedRT = makeAccountStore().load().accounts.first(where: {
                                $0.email.caseInsensitiveCompare(authEmail) == .orderedSame
                            })?.token.refreshToken {
                                sessionRefreshToken = matchedRT
                            } else if emailChanged {
                                sessionRefreshToken = nil
                            }
                        }
                        sessionAccountEmail = authEmail
                    }
                    if let m = signals.model, (activeSessionModel == nil || userHasTypedInSession) {
                        logReportedModel = true
                        activeSessionModel = m
                        activeSessionEffort = signals.effort
                    }
                    if let mode = signals.cycleMode {
                        activeSessionMode = mode
                    }
                }

                // Never guess while waiting for a per-process log or replace an explicit resume target.
                if logTailer == nil, trackedConversationId == nil, hasActiveTurn,
                   let detected = CLIConversationMonitor.detectActiveConversationId(
                       in: convDir,
                       baselineMtimes: baselineMtimes,
                       sessionStart: spawnStart,
                       cwd: cwd
                   ) {
                    adoptConversationId(detected, fromLog: false)
                }

                // 5b. Check for manual account switch from Open AGManager Tray / GUI
                let credFP = credentialFileFingerprint()
                if !credFP.isEmpty && credFP != lastCredFingerprint {
                    if let snap = try? withCredentialSnapshot({ snapshot in
                        if snapshot != nil { lastCredFingerprint = credentialFileFingerprint() }
                        return snapshot
                    }), !snap.refreshToken.isEmpty {
                        let matchedAccount = makeAccountStore().load().accounts
                            .first(where: { $0.token.refreshToken == snap.refreshToken })
                        let switchedEmail = matchedAccount?.email
                        let isSameEmail = (switchedEmail != nil && sessionAccountEmail != nil
                            && switchedEmail!.caseInsensitiveCompare(sessionAccountEmail!) == .orderedSame)

                        if (sessionRefreshToken == nil && sessionAccountEmail == nil) || isSameEmail {
                            sessionRefreshToken = snap.refreshToken
                            if let e = switchedEmail { sessionAccountEmail = e }
                        } else if snap.refreshToken != sessionRefreshToken {
                            sessionRefreshToken = snap.refreshToken
                            sessionAccountEmail = switchedEmail
                            let displayEmail = switchedEmail ?? "new account"
                            stopChildGracefully(child)
                            writeStdout("\r\n\u{1B}[2K\u{1B}[38;5;141m↻ Open AGManager\u{1B}[0m · switched active account to \u{1B}[1;32m\(displayEmail)\u{1B}[0m · reloading session in place…\u{1B}[K\r\n")
                            currentArgs = CLIWrapperArgBuilder.buildResumeArguments(
                                originalArgs: userArgs,
                                conversationId: trackedConversationId,
                                autoContinuePrompt: nil,
                                overrideModel: activeSessionModel,
                                overrideEffort: activeSessionEffort,
                                overrideMode: activeSessionMode
                            )
                            shouldRespawn = true
                            break childLoop
                        }
                    }
                }

                // 5c. Check SQLite gen_metadata for live model/effort + quota exhaustion / verification block
                var triggerFound: (trigger: CLIAutoRotateTrigger, failedModel: String?, fromSQLite: Bool)? = nil
                if let convId = trackedConversationId {
                    let dbURL = convDir.appendingPathComponent("\(convId).db")
                    let fp = CLIConversationMonitor.fileFingerprint(forDB: dbURL)
                    if fp != lastGenFingerprint {
                        if let row = CLIConversationMonitor.latestGenRow(in: dbURL) {
                            // A busy/empty SQLite read isn't an observation; retry even if the WAL stops changing.
                            lastGenFingerprint = fp
                            if row.rowIdx < lastHandledGenIdx {
                                // Conversation was rewound to an earlier step — re-baseline without false-triggering
                                lastHandledGenIdx = row.rowIdx
                            } else if row.rowIdx > lastHandledGenIdx {
                                lastHandledGenIdx = row.rowIdx
                                let isErrorRow = (row.error != nil && !(row.error?.isEmpty ?? true))
                                if let m = row.model, !m.isEmpty, (!isErrorRow || activeSessionModel == nil) {
                                    activeSessionModel = m
                                    activeSessionEffort = row.effort
                                }
                                if let errStr = row.error,
                                   let trig = CLIQuotaErrorClassifier.classifyGenMetadataError(errStr) {
                                    triggerFound = (trig, activeSessionModel ?? row.model, true)
                                    pendingPTYTrigger = nil
                                }
                            }
                        }
                    }
                }

                // 5d. Secondary PTY output detector (after 0.85s debounce so agy finishes writing WAL & log).
                // A different DB may belong to a sibling terminal or agy-pool. Verify against this account.
                if triggerFound == nil, let pending = pendingPTYTrigger, now - pending.detectedAt >= 0.85 {
                    pendingPTYTrigger = nil
                    ptyOutputTail = ""
                    if now >= ptySuppressUntil && hasActiveTurn {
                        if let eid = pending.match.errorId {
                            seenPTYErrorIds.insert(eid)
                        }
                        if logTailer == nil && isCustomAgyOverride && sessionRefreshToken == nil && sessionAccountEmail == nil {
                            // Isolated mock/test mode without account store
                            triggerFound = (pending.match.trigger, activeSessionModel, false)
                        } else if verifyPTYTriggerAgainstLiveQuota(
                            currentRefreshToken: sessionRefreshToken,
                            currentEmail: sessionAccountEmail,
                            trigger: pending.match.trigger,
                            failedModel: activeSessionModel
                        ) {
                            triggerFound = (pending.match.trigger, activeSessionModel, false)
                        }
                    }
                }

                // 5e. Execute Smart Auto-Rotation if triggered!
                if let hit = triggerFound {
                    exhaustedExpiry = exhaustedExpiry.filter { $0.value > now }
                    rotationTimestamps = rotationTimestamps.filter { now - $0 < 300 }

                    let storedAccounts = makeAccountStore().load().accounts
                    let activeId = sessionRefreshToken.flatMap { rt in
                        storedAccounts.first(where: { $0.token.refreshToken == rt })?.id
                    } ?? sessionAccountEmail.flatMap { em in
                        storedAccounts.first(where: { $0.email.caseInsensitiveCompare(em) == .orderedSame })?.id
                    }

                    // Allow immediate failover if a newly switched account immediately hits 429/403
                    // (bounded by `rotationTimestamps.count < 6`), while keeping 8s debounce on the same account.
                    let cooldownOK = (now - lastAutoRotateAt) >= 8.0
                        || (activeId != nil && activeId != lastAutoRotatedAccountId)
                    let budgetOK = rotationTimestamps.count < 6
                    if cooldownOK && budgetOK {
                        let reasonLabel: String = {
                            switch hit.trigger {
                            case .quotaExhausted(let hint):
                                return hint.map { "quota reached (resets in \($0))" } ?? "quota reached"
                            case .verificationRequired:
                                return "verification required (403)"
                            }
                        }()

                        if let activeId {
                            exhaustedExpiry[activeId] = now + 600
                        }

                        let effectiveModel = hit.failedModel ?? activeSessionModel
                        let (outcome, errMsg) = pickAndSwitchNextAccount(
                            currentRefreshToken: sessionRefreshToken,
                            currentEmail: sessionAccountEmail,
                            failedModel: effectiveModel,
                            exhaustedIds: Set(exhaustedExpiry.keys),
                            homeDirectory: effectiveHomeURL,
                            usesGlobalCredentials: usesGlobalCredentials
                        )

                        if let outcome {
                            lastAutoRotateAt = now
                            lastAutoRotatedAccountId = activeId
                            rotationTimestamps.append(now)
                            sessionRefreshToken = outcome.nextAccount.token.refreshToken
                            sessionAccountEmail = outcome.nextAccount.email
                            stopChildGracefully(child)
                            let prevStr = outcome.previousEmail ?? "current account"
                            let pctStr = outcome.nextAccount.quota != nil ? " (\(outcome.quotaPercent)%)" : ""
                            let modelDesc = activeSessionModel.map { m in
                                activeSessionEffort.map { " · \(m) (\($0))" } ?? " · \(m)"
                            } ?? ""
                            writeStdout(
                                "\r\n\u{1B}[2K\u{1B}[38;5;141m↻ Open AGManager\u{1B}[0m · \(reasonLabel) on \u{1B}[2m\(prevStr)\u{1B}[0m → switched to \u{1B}[1;32m\(outcome.nextAccount.email)\u{1B}[0m\u{1B}[32m\(pctStr)\u{1B}[0m\(modelDesc) · resuming…\u{1B}[K\r\n"
                            )
                            let continuePrompt: String? = (trackedConversationId != nil && !autoContinueDisabled)
                                ? "Continue from where you left off."
                                : nil
                            currentArgs = CLIWrapperArgBuilder.buildResumeArguments(
                                originalArgs: userArgs,
                                conversationId: trackedConversationId,
                                autoContinuePrompt: continuePrompt,
                                overrideModel: activeSessionModel,
                                overrideEffort: activeSessionEffort,
                                overrideMode: activeSessionMode
                            )
                            shouldRespawn = true
                            break childLoop
                        } else if now - lastAllExhaustedNoticeAt > 30 {
                            lastAllExhaustedNoticeAt = now
                            writeStdout(
                                "\r\n\u{1B}[2K\u{1B}[33m⚠ Open AGManager\u{1B}[0m · \(reasonLabel), could not auto-rotate: \(errMsg ?? "no alternate account")\u{1B}[K\r\n"
                            )
                        }
                    }
                }
            }
        }

        if !shouldRespawn {
            return finalExitCode
        }
    }
}

exit(runMain())
