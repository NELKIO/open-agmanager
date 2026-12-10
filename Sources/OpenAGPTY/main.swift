import Darwin
import Foundation
import OpenAGCore

@_silgen_name("proc_listchildpids")
private func c_proc_listchildpids(_ ppid: Int32, _ buffer: UnsafeMutableRawPointer?, _ buffersize: Int32) -> Int32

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

/// Recursively lists all live descendant PIDs of `rootPID` using macOS `proc_listchildpids` (zero subprocesses).
private func collectDescendantPIDs(rootPID: pid_t) -> [pid_t] {
    var visited = Set<pid_t>([rootPID])
    var result: [pid_t] = []
    var queue: [pid_t] = [rootPID]
    var buf = [Int32](repeating: 0, count: 128)

    while !queue.isEmpty {
        let cur = queue.removeFirst()
        let rawCount = c_proc_listchildpids(cur, &buf, Int32(buf.count * MemoryLayout<Int32>.size))
        guard rawCount > 0 else { continue }
        let count = Int(rawCount)
        for i in 0..<min(count, buf.count) {
            let child = pid_t(buf[i])
            if child > 1 && visited.insert(child).inserted {
                result.append(child)
                queue.append(child)
            }
        }
    }
    return result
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
    let selfPath = URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().path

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

private func pickAndSwitchNextAccount(
    currentRefreshToken: String?,
    failedModel: String?,
    exhaustedIds: Set<String>
) -> (outcome: RotationOutcome?, errorMessage: String?) {
    let store = AccountStore()
    let allAccounts = store.load().accounts
    let currentAccount = currentRefreshToken.flatMap { rt in
        allAccounts.first(where: { $0.token.refreshToken == rt })
    }

    var excluded = exhaustedIds
    if let cur = currentAccount {
        excluded.insert(cur.id)
    }

    // Filter to enabled, non-revoked, non-exhausted accounts that support the failed model family.
    // Allow accounts with a stale transient `lastError` to be re-probed live below; `rankedHealthyAccounts`
    // will still filter them out if the live probe fails.
    let preliminary = allAccounts.filter { acc in
        guard !acc.isDisabled else { return false }
        guard !acc.token.refreshToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return false }
        guard acc.quota?.isForbidden != true, acc.quota?.needsVerification != true else { return false }
        guard !excluded.contains(acc.id) else { return false }
        if let rt = currentRefreshToken, !rt.isEmpty, acc.token.refreshToken == rt { return false }
        return acc.supportsModel(failedModel)
    }

    guard !preliminary.isEmpty else {
        return (nil, "no other healthy enabled accounts available in Open AGManager pool")
    }

    // Refresh quotas in parallel for candidates (strictly read-only metadata, 6s budget)
    let refreshedBox = LockedBox<[ManagedAccount]>(preliminary)
    let sem = DispatchSemaphore(value: 0)
    Task.detached(priority: .userInitiated) {
        let updated: [ManagedAccount] = await withTaskGroup(of: ManagedAccount.self) { group in
            for acc in preliminary {
                group.addTask {
                    await fetchFreshQuotaReadOnly(acc)
                }
            }
            var list: [ManagedAccount] = []
            for await item in group {
                list.append(item)
            }
            return list
        }
        refreshedBox.set(updated)
        sem.signal()
    }
    _ = sem.wait(timeout: .now() + 6.0)

    let freshCandidates = refreshedBox.get()
    _ = try? store.mergeExisting(freshCandidates)

    let ranked = AccountRotation.rankedHealthyAccounts(freshCandidates, modelHint: failedModel)
        .filter { acc in
            if acc.quota == nil { return true }
            return acc.effectiveQuotaPercentage(forModelHint: failedModel) > 0
        }

    // Prefer accounts with >= 5% remaining quota, fall back to any > 0%
    let chosen = ranked.first(where: { $0.quota == nil || $0.effectiveQuotaPercentage(forModelHint: failedModel) >= 5 })
        ?? ranked.first

    guard var target = chosen else {
        return (nil, "all other enabled accounts currently have 0% remaining quota")
    }

    // Refresh target's access token if expired so agy starts cleanly
    if target.token.isExpiredOrExpiringSoon {
        let tokenBox = LockedBox<OAuthTokenData?>(nil)
        let tSem = DispatchSemaphore(value: 0)
        let rt = target.token.refreshToken
        Task.detached(priority: .userInitiated) {
            if let freshTok = try? await GoogleAPIClient.refreshAccessToken(refreshToken: rt) {
                tokenBox.set(freshTok)
            }
            tSem.signal()
        }
        _ = tSem.wait(timeout: .now() + 5.0)
        if let freshTok = tokenBox.get() {
            target.token = freshTok
        }
    }

    target.lastUsed = Int64(Date().timeIntervalSince1970)
    do {
        try CLICredentialStore.switchActiveCLIAccount(target)
        _ = try? store.updateToken(
            accountId: target.id,
            email: target.email,
            token: target.token,
            lastUsed: target.lastUsed
        )
        CLIShellWrapperInstaller.postAccountChangedNotification()
        let pct = target.effectiveQuotaPercentage(forModelHint: failedModel)
        return (RotationOutcome(previousEmail: currentAccount?.email, nextAccount: target, quotaPercent: pct), nil)
    } catch {
        return (nil, error.localizedDescription)
    }
}

private func fetchFreshQuotaReadOnly(_ account: ManagedAccount) async -> ManagedAccount {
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
    } catch {
        // Keep existing cached quota on transient network errors during rotation check
    }
    return acc
}

private final class LockedBox<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var value: T
    init(_ value: T) { self.value = value }
    func get() -> T { lock.withLock { value } }
    func set(_ next: T) { lock.withLock { value = next } }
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
    posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_SETSID))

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
/// Also collects all descendant PIDs (including background tool processes in separate process groups) so
/// zero orphan processes survive even if `SIGKILL` fallback is needed.
private func stopChildGracefully(_ child: SpawnedChild, flushStdout: Bool = true) {
    var trackedDescendants = Set(collectDescendantPIDs(rootPID: child.pid))

    // Send SIGTERM to the child's process group (and pid) so agy runs its graceful shutdown + WAL checkpoint
    _ = kill(-child.pid, SIGTERM)
    _ = kill(child.pid, SIGTERM)

    let deadline = Date().timeIntervalSince1970 + 3.0
    var status: Int32 = 0
    var exited = false
    var buf = [UInt8](repeating: 0, count: 4096)

    while Date().timeIntervalSince1970 < deadline {
        // Capture any newly spawned children while waiting
        for d in collectDescendantPIDs(rootPID: child.pid) {
            trackedDescendants.insert(d)
        }
        // Drain any remaining terminal cleanup bytes from child (strictly time-bounded so we never hang!)
        var pfd = pollfd(fd: child.masterFD, events: Int16(POLLIN), revents: 0)
        if poll(&pfd, 1, 50) > 0 && (pfd.revents & Int16(POLLIN)) != 0 {
            let n = Darwin.read(child.masterFD, &buf, buf.count)
            if n > 0 && flushStdout {
                writeAll(fd: STDOUT_FILENO, bytes: buf, count: n, maxWaitMs: 60)
            }
        }
        let w = waitpid(child.pid, &status, WNOHANG)
        if w == child.pid || (w < 0 && errno == ECHILD) {
            exited = true
            break
        }
    }

    if !exited {
        for d in collectDescendantPIDs(rootPID: child.pid) {
            trackedDescendants.insert(d)
        }
        _ = kill(-child.pid, SIGKILL)
        _ = kill(child.pid, SIGKILL)
        _ = waitpid(child.pid, &status, 0)
    }

    // Ensure no background / grandchild process (e.g. separate PGID tool worker) survived
    let survivors = trackedDescendants.filter { isProcessAlive($0) }
    if !survivors.isEmpty {
        for pid in survivors {
            let pgid = getpgid(pid)
            if pgid == pid && pgid > 1 {
                _ = kill(-pgid, SIGTERM)
            }
            _ = kill(pid, SIGTERM)
        }
        let graceEnd = Date().timeIntervalSince1970 + 0.4
        while Date().timeIntervalSince1970 < graceEnd {
            if survivors.allSatisfy({ !isProcessAlive($0) }) { break }
            usleep(40_000)
        }
        for pid in survivors where isProcessAlive(pid) {
            let pgid = getpgid(pid)
            if pgid == pid && pgid > 1 {
                _ = kill(-pgid, SIGKILL)
            }
            _ = kill(pid, SIGKILL)
        }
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
        let active = CLICredentialStore.readLocalFileCredentials().flatMap { snap in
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
        guard let attrs = try? FileManager.default.attributesOfItem(atPath: credURL.path) else { return "" }
        let mtime = (attrs[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let size = (attrs[.size] as? NSNumber)?.uint64Value ?? 0
        let inode = (attrs[.systemFileNumber] as? NSNumber)?.uint64Value ?? 0
        return "\(mtime):\(size):\(inode)"
    }

    let initialModelEffort = CLIWrapperArgBuilder.extractModelAndEffort(from: userArgs)
    var activeSessionModel: String? = initialModelEffort.model
    var activeSessionEffort: String? = initialModelEffort.effort
    var activeSessionMode: String? = CLIWrapperArgBuilder.extractMode(from: userArgs)
    var trackedConversationId = CLIWrapperArgBuilder.extractExplicitConversationId(from: userArgs)
    var currentArgs = userArgs
    var sessionRefreshToken = CLICredentialStore.readCurrentCLICredentials(homeDirectory: effectiveHomeURL)?.refreshToken
    var lastCredFingerprint = credentialFileFingerprint()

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

    func argsContainInteractivePrompt(_ args: [String]) -> Bool {
        for a in args {
            if a == "--" { break }
            if a == "-i" || a == "--prompt-interactive"
                || a.hasPrefix("-i=") || a.hasPrefix("--prompt-interactive=") {
                return true
            }
        }
        return false
    }

    // Exhausted account cooldown tracking & anti-loop rate limiter
    var exhaustedExpiry: [String: TimeInterval] = [:]
    var rotationTimestamps: [TimeInterval] = []
    var lastAutoRotateAt: TimeInterval = 0
    var lastAllExhaustedNoticeAt: TimeInterval = 0
    let autoContinueDisabled = env["OPENAG_NO_AUTO_CONTINUE"] == "1"
    var spawnGeneration = 0

    while true {
        spawnGeneration += 1
        let spawnStart = Date().timeIntervalSince1970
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
                    spawnArgs.append("--log-file")
                    spawnArgs.append(tmpURL.path)
                }
                logTailer = CLILogFileTailer(url: tmpURL, startAtEnd: false)
            }
        }
        let hasInteractivePromptInSpawn = argsContainInteractivePrompt(currentArgs)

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

        guard let child = spawnInPTY(executablePath: realAgyPath, args: spawnArgs) else {
            restoreTerminal()
            fputs("agy-pty: failed to launch \(realAgyPath) in PTY\n", stderr)
            return 1
        }

        var utf8Decoder = UTF8ChunkAccumulator()
        var ptyOutputTail = ""
        var ptyTriggerArmed = false
        var userHasTypedInSession = false
        var logIdentifiedConversation = false
        var pendingPTYTrigger: (trigger: CLIAutoRotateTrigger, detectedAt: TimeInterval)? = nil
        var lastMonitorCheck = spawnStart
        var finalExitCode: Int32 = 0
        var shouldRespawn = false

        func adoptConversationId(_ newId: String, fromLog: Bool) {
            guard newId != trackedConversationId else { return }
            trackedConversationId = newId
            let dbURL = convDir.appendingPathComponent("\(newId).db")
            let prevMtime = baselineMtimes[newId]
            let currentMtime = CLIConversationMonitor.latestMtime(forDB: dbURL)
            let canHaveNewTurn = userHasTypedInSession || hasInteractivePromptInSpawn

            // If this conversation DB already existed before this spawn (e.g. `agy -c` or `/resume` in TUI)
            // and either no new turn can have run yet or the DB has not been written since spawnStart,
            // baseline `lastHandledGenIdx` so yesterday's 429/403 row never false-triggers rotation!
            if prevMtime != nil && (!canHaveNewTurn || currentMtime <= (prevMtime ?? 0) + 0.001 || (fromLog && !hasInteractivePromptInSpawn)) {
                if let existing = CLIConversationMonitor.latestGenRow(in: dbURL) {
                    lastHandledGenIdx = existing.rowIdx
                    if activeSessionModel == nil, let m = existing.model {
                        activeSessionModel = m
                        activeSessionEffort = existing.effort
                    }
                } else {
                    lastHandledGenIdx = -1
                }
                lastGenFingerprint = CLIConversationMonitor.fileFingerprint(forDB: dbURL)
            } else {
                lastHandledGenIdx = -1
                lastGenFingerprint = ""
            }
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

            // 1. Terminal resize forwarding
            if ready > 0 && (pollfds[2].revents & Int16(POLLIN)) != 0 {
                _ = drainPipe(winchPipe.readFD)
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
                    userHasTypedInSession = true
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
                        let clean = CLIQuotaErrorClassifier.stripANSI(chunk)
                        if !clean.isEmpty {
                            // Catch mid-session `/model` switches directly from agy's status line,
                            // without letting a broken/Trial account's silent startup fallback overwrite
                            // an explicit `--model` flag before the user has interacted!
                            if (activeSessionModel == nil || userHasTypedInSession),
                               let statusME = CLIQuotaErrorClassifier.parseTUIStatusBarModelAndEffort(from: clean) {
                                activeSessionModel = statusME.model
                                activeSessionEffort = statusME.effort
                            }
                            if ptyTriggerArmed {
                                ptyOutputTail.append(clean)
                                if ptyOutputTail.count > 4096 {
                                    ptyOutputTail = String(ptyOutputTail.suffix(2048))
                                }
                                if pendingPTYTrigger == nil,
                                   let trig = CLIQuotaErrorClassifier.classifyPTYOutput(ptyOutputTail) {
                                    pendingPTYTrigger = (trig, Date().timeIntervalSince1970)
                                }
                            }
                        }
                    }
                } else if n == 0 {
                    // Child closed PTY
                    var status: Int32 = 0
                    _ = waitpid(child.pid, &status, 0)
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
                _ = waitpid(child.pid, &status, 0)
                close(child.masterFD)
                gActiveChildPID = -1
                finalExitCode = (status & 0x7F) == 0 ? ((status >> 8) & 0xFF) : (128 + (status & 0x7F))
                break childLoop
            }

            // 5. Periodic monitor tick (~350ms): per-process log, conversation ID, SQLite gen_metadata error, external tray switch
            let now = Date().timeIntervalSince1970
            if now - lastMonitorCheck >= 0.35 {
                lastMonitorCheck = now

                // Arm secondary PTY output detector only after initial `--resume` history replay window (3.5s)
                // so replayed historical quota errors on screen can never cause a false rotation loop!
                if !ptyTriggerArmed && (now - spawnStart) >= 3.5 {
                    ptyTriggerArmed = true
                    ptyOutputTail = ""
                }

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
                // real OAuth account, live `/model` overrides, and `Shift+Tab` execution mode.
                if let signals = logTailer?.poll() {
                    if let conv = signals.conversationId {
                        logIdentifiedConversation = true
                        adoptConversationId(conv, fromLog: true)
                    }
                    if let authEmail = signals.authenticatedEmail {
                        if let matched = AccountStore().load().accounts.first(where: {
                            $0.email.caseInsensitiveCompare(authEmail) == .orderedSame
                        }) {
                            sessionRefreshToken = matched.token.refreshToken
                        }
                    }
                    if let m = signals.model, (activeSessionModel == nil || userHasTypedInSession) {
                        activeSessionModel = m
                        activeSessionEffort = signals.effort
                    }
                    if let mode = signals.cycleMode {
                        activeSessionMode = mode
                    }
                }

                // Fallback conversation directory scan ONLY when per-process log has not yet identified
                // this process's root conversation (prevents subagent DBs or sibling terminals from hijacking).
                if !logIdentifiedConversation,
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
                    lastCredFingerprint = credFP
                    if let snap = CLICredentialStore.readLocalFileCredentials(homeDirectory: effectiveHomeURL),
                       !snap.refreshToken.isEmpty {
                        if sessionRefreshToken == nil {
                            sessionRefreshToken = snap.refreshToken
                        } else if snap.refreshToken != sessionRefreshToken {
                            sessionRefreshToken = snap.refreshToken
                            let switchedEmail = AccountStore().load().accounts
                                .first(where: { $0.token.refreshToken == snap.refreshToken })?.email ?? "new account"
                            stopChildGracefully(child)
                            writeStdout("\r\n\u{1B}[38;5;141m↻ Open AGManager\u{1B}[0m · switched active account to \u{1B}[1;32m\(switchedEmail)\u{1B}[0m · reloading session in place…\r\n")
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
                var triggerFound: (trigger: CLIAutoRotateTrigger, failedModel: String?)? = nil
                if let convId = trackedConversationId {
                    let dbURL = convDir.appendingPathComponent("\(convId).db")
                    let fp = CLIConversationMonitor.fileFingerprint(forDB: dbURL)
                    if fp != lastGenFingerprint {
                        lastGenFingerprint = fp
                        if let row = CLIConversationMonitor.latestGenRow(in: dbURL),
                           row.rowIdx > lastHandledGenIdx {
                            lastHandledGenIdx = row.rowIdx
                            let isErrorRow = (row.error != nil && !(row.error?.isEmpty ?? true))
                            if let m = row.model, !m.isEmpty, (!isErrorRow || activeSessionModel == nil) {
                                activeSessionModel = m
                                activeSessionEffort = row.effort
                            }
                            if let errStr = row.error,
                               let trig = CLIQuotaErrorClassifier.classifyGenMetadataError(errStr) {
                                triggerFound = (trig, activeSessionModel ?? row.model)
                                pendingPTYTrigger = nil
                            }
                        }
                    }
                }

                // 5d. Secondary PTY output detector (after 0.65s debounce so agy finishes writing WAL)
                if triggerFound == nil, let pending = pendingPTYTrigger, now - pending.detectedAt >= 0.65 {
                    triggerFound = (pending.trigger, activeSessionModel)
                    pendingPTYTrigger = nil
                    ptyOutputTail = ""
                }

                // 5e. Execute Smart Auto-Rotation if triggered!
                if let hit = triggerFound {
                    exhaustedExpiry = exhaustedExpiry.filter { $0.value > now }
                    rotationTimestamps = rotationTimestamps.filter { now - $0 < 300 }

                    let cooldownOK = (now - lastAutoRotateAt) >= 8.0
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

                        let activeId = sessionRefreshToken.flatMap { rt in
                            AccountStore().load().accounts.first(where: { $0.token.refreshToken == rt })?.id
                        }
                        if let activeId {
                            exhaustedExpiry[activeId] = now + 600
                        }

                        let effectiveModel = hit.failedModel ?? activeSessionModel
                        let (outcome, errMsg) = pickAndSwitchNextAccount(
                            currentRefreshToken: sessionRefreshToken,
                            failedModel: effectiveModel,
                            exhaustedIds: Set(exhaustedExpiry.keys)
                        )

                        if let outcome {
                            lastAutoRotateAt = now
                            rotationTimestamps.append(now)
                            sessionRefreshToken = outcome.nextAccount.token.refreshToken
                            lastCredFingerprint = credentialFileFingerprint()

                            stopChildGracefully(child)
                            let prevStr = outcome.previousEmail ?? "current account"
                            let pctStr = outcome.nextAccount.quota != nil ? " (\(outcome.quotaPercent)%)" : ""
                            let modelDesc = activeSessionModel.map { m in
                                activeSessionEffort.map { " · \(m) (\($0))" } ?? " · \(m)"
                            } ?? ""
                            writeStdout(
                                "\r\n\u{1B}[38;5;141m↻ Open AGManager\u{1B}[0m · \(reasonLabel) on \u{1B}[2m\(prevStr)\u{1B}[0m → switched to \u{1B}[1;32m\(outcome.nextAccount.email)\u{1B}[0m\u{1B}[32m\(pctStr)\u{1B}[0m\(modelDesc) · resuming…\r\n"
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
                                "\r\n\u{1B}[33m⚠ Open AGManager\u{1B}[0m · \(reasonLabel), could not auto-rotate: \(errMsg ?? "no alternate account")\r\n"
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
