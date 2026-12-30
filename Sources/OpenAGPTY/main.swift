import Darwin
import Foundation
import MachO
import OpenAGCore

private func failure(_ text: String) -> CLICredentialError { .securityFailed(text) }
private func posixError() -> POSIXError { POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
private func warn(_ text: String) { fputs("agy-pty: \(terminalSafe(text))\n", stderr) }
private let env = ProcessInfo.processInfo.environment
private let home: URL = {
    if let path = env["HOME"], !path.isEmpty { return URL(fileURLWithPath: path, isDirectory: true) }
    return FileManager.default.homeDirectoryForCurrentUser
}()
private let global = home.standardizedFileURL.path == FileManager.default.homeDirectoryForCurrentUser.standardizedFileURL.path
private let cliDir = home.appendingPathComponent(".gemini/antigravity-cli")
private let conversations = cliDir.appendingPathComponent("conversations")
private let store: AccountStore = {
    if let path = env["OPENAG_ACCOUNTS_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines), !path.isEmpty {
        return AccountStore(fileURL: URL(fileURLWithPath: path))
    }
    return AccountStore()
}()

// MARK: - Signal and terminal lifetime

private struct Signals: Sendable {
    let termination: CLISignalPipe
    let resize: CLISignalPipe
    let mask: sigset_t

    init() throws {
        var block = sigset_t()
        sigemptyset(&block)
        for sig in [SIGINT, SIGTERM, SIGHUP, SIGWINCH] { sigaddset(&block, sig) }
        mask = block
        guard sigprocmask(SIG_BLOCK, &block, nil) == 0 else { throw posixError() }
        termination = try CLISignalPipe()
        resize = try CLISignalPipe()
    }

    func install() throws {
        signal(SIGCHLD, SIG_DFL)
        signal(SIGPIPE, SIG_IGN)
        signal(SIGTTOU, SIG_IGN)
        let handler: @convention(c) (Int32) -> Void = { sig in
            let saved = errno
            var byte = UInt8(truncatingIfNeeded: sig)
            let fd = sig == SIGWINCH ? signals.resize.writeFD : signals.termination.writeFD
            while Darwin.write(fd, &byte, 1) < 0 && errno == EINTR {}
            errno = saved
        }
        for sig in [SIGINT, SIGTERM, SIGHUP, SIGWINCH] { signal(sig, handler) }
        // Lock acquisition must itself be interruptible. Mask again for the raw-mode transition.
        try setBlocked(false)
    }

    func setBlocked(_ blocked: Bool) throws {
        var set = mask
        guard sigprocmask(blocked ? SIG_BLOCK : SIG_UNBLOCK, &set, nil) == 0 else { throw posixError() }
    }
}

private let signals: Signals = {
    do { return try Signals() }
    catch { warn("cannot initialize signal pipes"); exit(1) }
}()
private func cancelled() -> Bool { signals.termination.pending() }
private func checkCancellation() throws { if cancelled() { throw CancellationError() } }
private func windowSize() -> winsize {
    var size = winsize()
    _ = ioctl(STDIN_FILENO, TIOCGWINSZ, &size)
    if size.ws_row == 0 { size.ws_row = 30 }
    if size.ws_col == 0 { size.ws_col = 120 }
    return size
}

private final class Terminal {
    private var original: termios?
    private var flags: Int32?
    private var output = Data()
    var capacity: Int { max(0, 256 * 1024 - output.count) }
    var pending: Bool { !output.isEmpty }

    func enter() throws {
        var attrs = termios()
        guard tcgetattr(STDIN_FILENO, &attrs) == 0 else { throw posixError() }
        let saved = fcntl(STDOUT_FILENO, F_GETFL)
        guard saved >= 0, fcntl(STDOUT_FILENO, F_SETFL, saved | O_NONBLOCK) == 0 else { throw posixError() }
        flags = saved
        original = attrs
        cfmakeraw(&attrs)
        guard tcsetattr(STDIN_FILENO, TCSANOW, &attrs) == 0 else { throw posixError() }
    }

    func enqueue(_ bytes: ArraySlice<UInt8>) { output.append(contentsOf: bytes) }

    func flush() throws {
        guard pending else { return }
        let n = output.withUnsafeBytes { Darwin.write(STDOUT_FILENO, $0.baseAddress, min(16384, $0.count)) }
        if n > 0 { output.removeFirst(n) }
        else if n < 0 && errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK { throw posixError() }
    }

    private func drain(for seconds: Double, interruptible: Bool) {
        let until = DispatchTime.now() + seconds
        var fd = pollfd(fd: STDOUT_FILENO, events: Int16(POLLOUT), revents: 0)
        while pending && DispatchTime.now() < until {
            if interruptible && cancelled() { break }
            if poll(&fd, 1, 15) > 0 {
                guard fd.revents & Int16(POLLOUT) != 0 else { break }
                do { try flush() } catch { break }
            }
        }
    }

    func banner(_ line: String) {
        let notice = "\r\n\u{1B}[2K\u{1B}[38;5;141m↻ Open AGManager\u{1B}[0m · \(terminalSafe(line).prefix(2048))\u{1B}[K\r\n"
        guard notice.utf8.count <= capacity else { return }
        output.append(contentsOf: notice.utf8)
        drain(for: 0.15, interruptible: true)
    }

    func leave() {
        guard let flags else { return }
        drain(for: 0.4, interruptible: true)
        output.removeAll()
        // Independent of child cleanup forwarding, even on SIGTERM or a full queue.
        if isatty(STDOUT_FILENO) == 1 {
            output.append(contentsOf: "\u{1B}[?1000l\u{1B}[?1002l\u{1B}[?1003l\u{1B}[?1006l\u{1B}[?2004l\u{1B}[?1049l\u{1B}[?25h\u{1B}[0m".utf8)
            try? flush()
            drain(for: 0.12, interruptible: false)
        }
        if var original {
            while tcsetattr(STDIN_FILENO, TCSANOW, &original) < 0 && errno == EINTR {}
        }
        while fcntl(STDOUT_FILENO, F_SETFL, flags) < 0 && errno == EINTR {}
        self.flags = nil
        original = nil
        output.removeAll()
    }
}

// MARK: - Child supervision (passthrough inherits stdio; both paths pin the process group)

private final class Child {
    let terminal: Terminal?
    private var master: Int32 = -1
    private var pid: pid_t = -1
    private var transferred = false
    private var input = Data()
    private var eof = false
    private var buffer = [UInt8](repeating: 0, count: 8192)
    private(set) var code: Int32?

    init(interactive: Bool) { terminal = interactive ? Terminal() : nil }

    func spawn(path: String, args: [String]) throws {
        var actions: posix_spawn_file_actions_t?
        guard posix_spawn_file_actions_init(&actions) == 0 else { throw POSIXError(.ENOMEM) }
        defer { posix_spawn_file_actions_destroy(&actions) }
        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else { throw POSIXError(.ENOMEM) }
        defer { posix_spawnattr_destroy(&attr) }
        var defaults = sigset_t()
        sigemptyset(&defaults)
        for sig in [SIGPIPE, SIGINT, SIGTERM, SIGHUP, SIGWINCH, SIGTSTP, SIGTTIN, SIGTTOU] { sigaddset(&defaults, sig) }
        var flags = Int16(POSIX_SPAWN_SETSIGDEF)
        var slave: Int32 = -1
        defer { if slave >= 0 { close(slave) } }
        let handOff = terminal == nil && isatty(STDIN_FILENO) == 1 && tcgetpgrp(STDIN_FILENO) == getpgrp()
        if let terminal {
            var size = windowSize()
            guard openpty(&master, &slave, nil, nil, &size) == 0, let name = ptsname(master) else { throw posixError() }
            let mode = fcntl(master, F_GETFL)
            guard mode >= 0, fcntl(master, F_SETFL, mode | O_NONBLOCK) == 0,
                  fcntl(master, F_SETFD, FD_CLOEXEC) == 0, fcntl(slave, F_SETFD, FD_CLOEXEC) == 0,
                  posix_spawn_file_actions_addopen(&actions, STDIN_FILENO, name, O_RDWR, 0) == 0,
                  posix_spawn_file_actions_adddup2(&actions, STDIN_FILENO, STDOUT_FILENO) == 0,
                  posix_spawn_file_actions_adddup2(&actions, STDIN_FILENO, STDERR_FILENO) == 0 else { throw POSIXError(.EIO) }
            flags |= Int16(POSIX_SPAWN_SETSID)
            try signals.setBlocked(true)
            do { try terminal.enter() }
            catch { try? signals.setBlocked(false); throw error }
            try signals.setBlocked(false)
        } else {
            flags |= Int16(POSIX_SPAWN_SETPGROUP)
            if handOff { flags |= Int16(POSIX_SPAWN_START_SUSPENDED) }
            guard posix_spawnattr_setpgroup(&attr, 0) == 0 else { throw POSIXError(.EINVAL) }
        }
        guard posix_spawnattr_setsigdefault(&attr, &defaults) == 0,
              posix_spawnattr_setflags(&attr, flags) == 0 else { throw POSIXError(.EINVAL) }
        var argv = ([path] + args).map { strdup($0) }
        defer { for ptr in argv { free(ptr) } }
        guard !argv.contains(nil) else { throw POSIXError(.ENOMEM) }
        argv.append(nil)
        try checkCancellation()
        var childPID: pid_t = -1
        let rc = posix_spawn(&childPID, path, &actions, &attr, &argv, environ)
        guard rc == 0, childPID > 1 else { throw POSIXError(POSIXErrorCode(rawValue: rc) ?? .EIO) }
        pid = childPID
        if handOff {
            guard tcgetpgrp(STDIN_FILENO) == getpgrp(), tcsetpgrp(STDIN_FILENO, pid) == 0 else { throw posixError() }
            transferred = true
            guard kill(pid, SIGCONT) == 0 else { throw posixError() }
        }
    }

    private func observe(authenticating: Bool) throws {
        guard code == nil else { return }
        var status: Int32 = 0
        let rc = waitpid(pid, &status, WNOHANG | WUNTRACED)
        if rc < 0 && errno != EINTR {
            let error = posixError()
            if errno == ECHILD { code = 1 }
            throw error
        }
        guard rc == pid else { return }
        if status & 0x7f == 0x7f {
            let sig = (status >> 8) & 0xff
            // Never suspend with staged credentials or a startup lock. Once authenticated,
            // hand a normal job-control stop back to the shell with a cooked terminal.
            if !authenticating, let terminal, [SIGTSTP, SIGTTIN, SIGTTOU].contains(sig) {
                terminal.leave()
                try checkCancellation()
                _ = kill(getpid(), SIGSTOP)
                try checkCancellation()
                try terminal.enter()
                _ = kill(-pid, SIGCONT)
                return
            }
            throw failure("child stopped (signal \(sig)); closing session")
        }
        code = status & 0x7f == 0 ? (status >> 8) & 0xff : 128 + (status & 0x7f)
    }

    private func readMaster(_ terminal: Terminal, forward: Bool) throws -> ArraySlice<UInt8>? {
        let limit = forward ? min(terminal.capacity, buffer.count) : buffer.count
        guard limit > 0 else { return nil }
        let n = Darwin.read(master, &buffer, limit)
        if n > 0 {
            if forward { terminal.enqueue(buffer[..<n]) }
            return buffer[..<n]
        }
        if n == 0 || errno == EIO { eof = true }
        else if errno != EINTR && errno != EAGAIN && errno != EWOULDBLOCK { throw posixError() }
        return nil
    }

    /// Run a single bounded I/O iteration. Both startup and normal operation drain the PTY.
    func pump(timeout: Int32, monitor: Monitor?, authenticating: Bool = false) throws {
        try checkCancellation()
        guard let terminal else {
            try observe(authenticating: authenticating)
            if code == nil { _ = signals.termination.pending(timeoutMS: timeout) }
            try checkCancellation()
            return
        }
        let canRead = !eof && terminal.capacity > 0
        var descriptors = [
            pollfd(fd: signals.termination.readFD, events: Int16(POLLIN), revents: 0),
            pollfd(fd: signals.resize.readFD, events: Int16(POLLIN), revents: 0),
            pollfd(fd: input.count < 256 * 1024 && !eof ? STDIN_FILENO : -1, events: Int16(POLLIN), revents: 0),
            pollfd(fd: canRead || (!eof && !input.isEmpty) ? master : -1,
                   events: Int16((canRead ? POLLIN : 0) | (input.isEmpty ? 0 : POLLOUT)), revents: 0),
            pollfd(fd: terminal.pending ? STDOUT_FILENO : -1, events: Int16(POLLOUT), revents: 0)
        ]
        let rc = poll(&descriptors, nfds_t(descriptors.count), timeout)
        if rc < 0 && errno != EINTR { throw posixError() }
        try checkCancellation()
        if descriptors[1].revents != 0 {
            while signals.resize.readSignal() != nil {}
            monitor?.suppress(2.5)
            var size = windowSize()
            _ = ioctl(master, TIOCSWINSZ, &size)
            _ = kill(-pid, SIGWINCH)
        }
        let closed = Int16(POLLHUP | POLLERR | POLLNVAL)
        if descriptors[4].revents & closed != 0 { throw POSIXError(.EPIPE) }
        if descriptors[4].revents & Int16(POLLOUT) != 0 { try terminal.flush() }
        if descriptors[2].revents & Int16(POLLIN) != 0 {
            let n = Darwin.read(STDIN_FILENO, &buffer, buffer.count)
            if n > 0 {
                monitor?.consumeInput(buffer[..<n])
                input.append(contentsOf: buffer[..<n])
            } else if n == 0 { throw POSIXError(.EPIPE) }
            else if errno != EINTR && errno != EAGAIN { throw posixError() }
        } else if descriptors[2].revents & closed != 0 { throw POSIXError(.EPIPE) }
        if descriptors[3].revents & Int16(POLLOUT) != 0 && !input.isEmpty {
            let n = input.withUnsafeBytes { Darwin.write(master, $0.baseAddress, min($0.count, 8192)) }
            if n > 0 { input.removeFirst(n) }
            else if n < 0 && errno != EINTR && errno != EAGAIN { throw posixError() }
        }
        if canRead && descriptors[3].revents & (Int16(POLLIN) | closed) != 0,
           let bytes = try readMaster(terminal, forward: true) { monitor?.consumeOutput(bytes) }
        try observe(authenticating: authenticating)
        if code != nil {
            while terminal.capacity > 0 && !cancelled(), try readMaster(terminal, forward: true) != nil {}
        }
    }

    func stop() {
        guard pid > 1, code == nil else { return }
        _ = kill(-pid, SIGTERM)
        _ = kill(-pid, SIGCONT)
        let deadline = DispatchTime.now() + 2.5
        while DispatchTime.now() < deadline {
            var info = siginfo_t()
            let rc = waitid(P_PID, id_t(pid), &info, WNOHANG | WNOWAIT | WEXITED)
            if rc < 0 && errno == ECHILD { code = 1; return }
            if rc == 0 && info.si_pid == pid { break }
            if let terminal, !eof {
                _ = try? readMaster(terminal, forward: !cancelled() && terminal.capacity > 0)
                try? terminal.flush()
            }
            usleep(15_000)
        }
        _ = kill(-pid, SIGKILL)
        while waitpid(pid, nil, 0) < 0 && errno == EINTR {}
        code = 128 + SIGTERM
    }

    func finish() {
        stop()
        if transferred {
            let foreground = tcgetpgrp(STDIN_FILENO)
            if foreground == pid || foreground == 0 { _ = tcsetpgrp(STDIN_FILENO, getpgrp()) }
        }
        if master >= 0 { close(master); master = -1 }
        terminal?.leave()
    }
}

// MARK: - Turn and generation monitoring

private struct Session {
    var conversation: String?
    var model: String?
    var effort: String?
    var mode: String?

    init(args: [String]) {
        conversation = CLIWrapperArgBuilder.extractExplicitConversationId(from: args)
        (model, effort) = CLIWrapperArgBuilder.extractModelAndEffort(from: args)
        mode = CLIWrapperArgBuilder.extractMode(from: args)
    }
}

private struct Hit {
    let trigger: CLIAutoRotateTrigger
    let sqlite: Bool
}

private final class Monitor {
    private var baseline = CLIConversationMonitor.snapshotMtimes(in: conversations)
    private let cwd = FileManager.default.currentDirectoryPath
    private let log: CLILogFileTailer?
    private var start = Date().timeIntervalSince1970
    private var rows: [String: (index: Int, error: String?)] = [:]
    private var uncertain = Set<String>()
    private var fingerprint = ""
    private var decoder = UTF8ChunkAccumulator()
    private var stripper = ANSIStreamStripper()
    private var classifier = CLIInputClassifier()
    private var typed = false
    private var activeTurn: Bool
    private var logModel = false
    private var suppressUntil: TimeInterval = 0
    private var scannedStatusModel = false
    private var statusLine = ""
    private var tail = ""
    private var pending: (match: CLIQuotaErrorClassifier.PTYQuotaMatch, at: TimeInterval)?
    private(set) var session: Session
    var seen: Set<String>

    init(log: CLIPrivateLog, args: [String], session: Session, seen: Set<String>) throws {
        self.log = env["OPENAG_DISABLE_LOG_MONITOR"] == "1" ? nil : CLILogFileTailer(url: log.url)
        activeTurn = CLIWrapperArgBuilder.hasPromptFlag(args)
        self.session = session
        self.seen = seen
        // Capture existing generations BEFORE launch, never on a later log adoption tick.
        if let initial = session.conversation, !initial.contains("/") { baselineRow(initial) }
        for id in baseline.keys where id != session.conversation {
            try checkCancellation()
            baselineRow(id)
        }
    }

    func started() throws {
        // Refresh only databases that changed during the lock wait. Do not query the entire
        // history under the credential lock or take a post-spawn baseline on log adoption.
        let current = CLIConversationMonitor.snapshotMtimes(in: conversations)
        for (id, mtime) in current where baseline[id] != mtime || uncertain.contains(id) {
            try checkCancellation()
            baselineRow(id)
        }
        for id in baseline.keys where current[id] == nil { rows[id] = nil; uncertain.remove(id) }
        baseline = current
        start = Date().timeIntervalSince1970
        suppress(3.5)
    }

    private func baselineRow(_ id: String) {
        switch CLIConversationMonitor.latestGenResult(in: conversations.appendingPathComponent("\(id).db")) {
        case .busy: uncertain.insert(id); return
        case .empty: rows[id] = (-1, nil)
        case .row(let row):
            rows[id] = (row.rowIdx, row.error)
            if session.conversation == id && session.model == nil { session.model = row.model; session.effort = row.effort }
        }
        uncertain.remove(id)
    }

    func suppress(_ duration: Double) {
        tail = ""; statusLine = ""; pending = nil; stripper.reset()
        suppressUntil = max(suppressUntil, Date().timeIntervalSince1970 + duration)
    }

    func consumeInput(_ bytes: ArraySlice<UInt8>) {
        let event = classifier.consume(bytes)
        if event.hasRealKeystroke { typed = true }
        if event.hasEnterKey && log == nil { activeTurn = true }
    }

    func consumeOutput(_ bytes: ArraySlice<UInt8>) {
        let clean = stripper.strip(decoder.decode(bytes))
        let now = Date().timeIntervalSince1970
        guard !clean.isEmpty, now >= suppressUntil else { return }
        if !logModel && (session.model == nil || scannedStatusModel || typed) {
            statusLine += clean
            if let parsed = CLIQuotaErrorClassifier.parseTUIStatusBarModelAndEffort(from: statusLine) {
                scannedStatusModel = true
                session.model = parsed.model; session.effort = parsed.effort
            }
            if let newline = statusLine.lastIndex(where: \.isNewline) { statusLine.removeSubrange(...newline) }
            statusLine = String(decoding: statusLine.utf8.suffix(2048), as: UTF8.self)
        }
        guard activeTurn else { return }
        tail += clean
        if pending?.match.errorId == nil, let match = CLIQuotaErrorClassifier.classifyPTYOutputDetailed(tail) {
            if let id = match.errorId, seen.contains(id) { tail = ""; pending = nil }
            else { pending = (match, pending?.at ?? now) }
        }
        // Classify the full redraw with overlap, then retain only a bounded suffix.
        tail = String(decoding: tail.utf8.suffix(4096), as: UTF8.self)
    }

    private func adopt(_ id: String) {
        guard id != session.conversation else { return }
        session.conversation = id
        fingerprint = ""
        suppress(3)
    }

    func tick(email: String) throws -> Hit? {
        if classifier.expireEscape() { typed = true }
        if let event = log?.poll() {
            if let auth = event.authenticatedEmail, auth.caseInsensitiveCompare(email) != .orderedSame {
                throw failure("authenticated account changed unexpectedly")
            }
            if let id = event.conversationId, id != session.conversation { adopt(id); activeTurn = false }
            if event.didRedraw { suppress(2) }
            if event.didCancelOrRewind {
                activeTurn = false; suppress(2)
                if let id = session.conversation { baselineRow(id) }
            }
            if event.didSendUserMessage || event.resumedActiveCascade { activeTurn = true }
            if let model = event.model, session.model == nil || typed {
                logModel = true; session.model = model; session.effort = event.effort
            }
            if let mode = event.cycleMode { session.mode = mode }
        }
        try checkCancellation()
        if log == nil, session.conversation == nil, activeTurn,
           let id = CLIConversationMonitor.detectActiveConversationId(in: conversations, baselineMtimes: baseline,
                                                                       sessionStart: start, cwd: cwd) { adopt(id) }
        if let id = session.conversation, !id.contains("/") {
            let url = conversations.appendingPathComponent("\(id).db")
            let fp = CLIConversationMonitor.fileFingerprint(forDB: url)
            if fp != fingerprint {
                switch CLIConversationMonitor.latestGenResult(in: url) {
                case .busy: break // leave fingerprint unchanged; retry
                case .empty: rows[id] = (-1, nil); fingerprint = fp; uncertain.remove(id)
                case .row(let row):
                    fingerprint = fp
                    let prior = rows.updateValue((row.rowIdx, row.error), forKey: id)
                    let wasBusy = uncertain.remove(id) != nil
                    let changed = prior?.index != row.rowIdx || prior?.error != row.error
                    if let model = row.model, session.model == nil || (changed && row.error?.isEmpty != false) {
                        session.model = model; session.effort = row.effort
                    }
                    if changed, !wasBusy || (row.timestamp ?? 0) >= Int64(start),
                       let error = row.error, let trigger = CLIQuotaErrorClassifier.classifyGenMetadataError(error) {
                        pending = nil
                        return Hit(trigger: trigger, sqlite: true)
                    }
                }
            }
        }
        let now = Date().timeIntervalSince1970
        if let pending, now - pending.at >= 0.85, now >= suppressUntil, activeTurn {
            self.pending = nil; tail = ""
            if let id = pending.match.errorId { seen.insert(id) }
            return Hit(trigger: pending.match.trigger, sqlite: false)
        }
        return nil
    }
}

// MARK: - Credential identity, startup and rotation

private typealias Snapshot = CLICredentialStore.GlobalSnapshot

private func validatedToken(_ snapshot: Snapshot) throws -> String {
    guard let credential = snapshot.credential,
          snapshot.owner == nil || snapshot.owner?.refreshToken == credential.refreshToken,
          snapshot.tokenFile == nil || snapshot.tokenFile?.refreshToken == credential.refreshToken else {
        throw failure("cannot establish an unambiguous active CLI account; verify or reselect it first")
    }
    return credential.refreshToken
}

private func credentialFingerprint() -> String {
    var st = stat()
    guard stat(cliDir.appendingPathComponent("antigravity-oauth-token").path, &st) == 0 else { return "" }
    return "\(st.st_mtimespec.tv_sec).\(st.st_mtimespec.tv_nsec):\(st.st_size):\(st.st_ino)"
}

private struct Login {
    let token: String
    let email: String
    let generation: UInt64?
    var fingerprint: String
}

private func launch(child: Child, path: String, log: CLIPrivateLog, monitor: Monitor?, informational: Bool) throws -> Login? {
    func launchLocked() throws -> Login? {
        try checkCancellation()
        if informational {
            // Even help/version must not outlive the lock with an unconfirmed identity.
            do {
                try child.spawn(path: path, args: log.arguments)
                let deadline = DispatchTime.now() + 6
                while child.code == nil && DispatchTime.now() < deadline {
                    try child.pump(timeout: 20, monitor: nil, authenticating: true)
                }
                guard child.code != nil else { throw POSIXError(.ETIMEDOUT) }
                return nil
            } catch { child.stop(); throw error }
        }
        if global {
            for name in [".agy-pool-in-progress", ".agy-pool-orig-keychain"] {
                var st = stat()
                guard lstat(SystemOps.appSupportDirectory.appendingPathComponent(name).path, &st) < 0 && errno == ENOENT
                else { throw failure("interrupted pool launch; verify CLI credentials") }
            }
        }
        let snapshot = try CLICredentialStore.globalSnapshotLocked(homeDirectory: home)
        try checkCancellation()
        let token = try validatedToken(snapshot)
        let accounts = try store.loadForCLI(isCancelled: cancelled).accounts
        try checkCancellation()
        let known = accounts.first { $0.token.refreshToken == token }?.email ?? snapshot.owner?.email ?? snapshot.credential?.email
        guard let email = known, email.contains("@"), terminalSafe(email) == email else { throw failure("cannot identify CLI login; import or reselect the active account") }
        let login = Login(token: token, email: email, generation: snapshot.generation, fingerprint: credentialFingerprint())
        let auth = CLILogFileTailer(url: log.url)
        try monitor?.started()
        do {
            try child.spawn(path: path, args: log.arguments)
            let deadline = DispatchTime.now() + 6
            while DispatchTime.now() < deadline {
                try checkCancellation()
                if let confirmed = auth.poll()?.authenticatedEmail {
                    guard confirmed.caseInsensitiveCompare(email) == .orderedSame else { break }
                    try checkCancellation()
                    return login
                }
                if child.code != nil { break }
                try child.pump(timeout: 20, monitor: monitor, authenticating: true)
            }
            throw failure("could not confirm startup authentication as the active CLI account")
        } catch {
            // Do not release the lock while an unconfirmed child can still read staged credentials.
            child.stop()
            throw error
        }
    }
    // HOME redirects the local token files, not necessarily the macOS Keychain. Always
    // serialize with agy-pool, then additionally protect the alternate home when present.
    return try CLICredentialStore.withKeychainLock(timeout: 20, isCancelled: cancelled) {
        if global { return try launchLocked() }
        return try CLICredentialStore.withKeychainLock(timeout: 20, isCancelled: cancelled, homeDirectory: home, launchLocked)
    }
}

private struct Rotation {
    var excluded: [String: TimeInterval] = [:]
    var timestamps: [TimeInterval] = []
    var lastID: String?
    var lastNotice: TimeInterval = 0

    mutating func rotate(hit: Hit, login: Login, model: String?) throws -> ManagedAccount? {
        try checkCancellation()
        // Capture before ANY quota or credential probe, including PTY corroboration.
        let expected = try CLICredentialStore.globalSnapshot(homeDirectory: home, timeout: 2, isCancelled: cancelled)
        try checkCancellation()
        guard try validatedToken(expected) == login.token, expected.generation == login.generation else { return nil }
        let accounts = try store.loadForCLI(isCancelled: cancelled).accounts
        try checkCancellation()
        guard let current = accounts.first(where: { $0.token.refreshToken == login.token && $0.email.caseInsensitiveCompare(login.email) == .orderedSame })
            ?? accounts.first(where: { $0.email.caseInsensitiveCompare(login.email) == .orderedSame }) else { return nil }
        let now = Date().timeIntervalSince1970
        timestamps.removeAll { now - $0 >= 300 }
        excluded = excluded.filter { $0.value > now }
        guard timestamps.count < 6, lastID != current.id || now - (timestamps.last ?? 0) >= 8 else { return nil }
        if !hit.sqlite {
            let probe = AGYPoolRefresh.collect([current], timeout: 5, isCancelled: cancelled) { account in
                try? await AGYPoolRefresh.probe(account, store: store)
            }
            try checkCancellation()
            guard let fresh = probe.first else { return nil }
            switch hit.trigger {
            case .verificationRequired:
                guard fresh.quota?.needsVerification == true || fresh.quota?.isForbidden == true else { return nil }
            case .quotaExhausted:
                guard let model, !model.isEmpty, let id = fresh.quota?.refreshID, id != current.quota?.refreshID,
                      case .fresh(let pct) = fresh.quotaObservation(forModelHint: model, refreshID: id, now: Date()), pct <= 5
                else { return nil }
            }
        }
        excluded[current.id] = now + 600
        let candidates = accounts.filter {
            excluded[$0.id] == nil && !$0.isDisabled && !$0.token.refreshToken.isEmpty && $0.token.refreshToken != login.token
                && $0.email.caseInsensitiveCompare(login.email) != .orderedSame && $0.quota?.isForbidden != true && $0.quota?.needsVerification != true
        }
        // Only completed probes are eligible. Failed grants, 401 retries, stale CAS writes and
        // timeouts cannot fall back to a cached ranking. Persisted OAuth successes survive all of them.
        let probed = AGYPoolRefresh.collect(candidates, timeout: 6, isCancelled: cancelled) { account in
            try? await AGYPoolRefresh.probe(account, store: store)
        }
        try checkCancellation()
        let latest = try store.loadForCLI(isCancelled: cancelled).accounts
        try checkCancellation()
        let valid = latest.filter { account in
            !account.token.isExpiredOrExpiringSoon && probed.contains {
                $0.id == account.id && $0.email == account.email && $0.token == account.token
            }
        }
        let ranked = AccountRotation.rankedHealthyAccounts(valid, modelHint: model)
        guard let target = AccountRotation.pickBestReplacement(from: ranked, modelHint: model) else {
            throw failure("no alternate account passed credential and quota checks")
        }
        try checkCancellation()
        guard try CLICredentialStore.switchActiveCLIAccount(target, expected: expected, homeDirectory: home,
                                                            timeout: 4, isCancelled: cancelled) else { return nil }
        try checkCancellation()
        if global { CLIShellWrapperInstaller.postAccountChangedNotification() }
        try checkCancellation()
        timestamps.append(now); lastID = current.id
        return target
    }
}

private func supervise(path: String, args: [String]) throws -> Int32 {
    let isTTY = isatty(STDIN_FILENO) == 1 && isatty(STDOUT_FILENO) == 1
    let interactive = !CLIWrapperArgBuilder.shouldPassthrough(args: args, isTTY: isTTY)
    let informational = args.count == 1 && ["--version", "-v", "--help", "-h", "help"].contains(args[0])
    var session = Session(args: args)
    var currentArgs = args
    var seen = Set<String>()
    var rotation = Rotation()
    while true {
        try checkCancellation()
        let log = try CLIPrivateLog(arguments: currentArgs, prefix: "openag-agy")
        defer { log.finish() }
        let monitor = try interactive ? Monitor(log: log, args: currentArgs, session: session, seen: seen) : nil
        let child = Child(interactive: interactive)
        defer { child.finish() }
        try checkCancellation()
        var login = try launch(child: child, path: path, log: log, monitor: monitor, informational: informational)
        try checkCancellation()
        var lastCheck = DispatchTime.now()
        var shouldRespawn = false
        while child.code == nil {
            try child.pump(timeout: 80, monitor: monitor)
            try checkCancellation()
            guard child.code == nil, let monitor, let terminal = child.terminal, var active = login,
                  DispatchTime.now() >= lastCheck + .milliseconds(350) else { continue }
            lastCheck = .now()
            let hit = try monitor.tick(email: active.email)
            try checkCancellation()
            var reload: String?
            var autoContinue = false
            let fp = credentialFingerprint()
            if !fp.isEmpty && fp != active.fingerprint {
                if let snapshot = try? CLICredentialStore.globalSnapshot(homeDirectory: home, timeout: 0.12, isCancelled: cancelled),
                   let token = try? validatedToken(snapshot) {
                    try checkCancellation()
                    if token != active.token {
                        reload = "active account changed · reloading session…"
                    } else {
                        active = Login(token: token, email: active.email, generation: snapshot.generation, fingerprint: fp)
                        login = active
                    }
                }
            }
            try checkCancellation()
            if reload == nil, let hit {
                if case .quotaExhausted = hit.trigger, !hit.sqlite, monitor.session.model == nil { continue }
                do {
                    if let target = try rotation.rotate(hit: hit, login: active, model: monitor.session.model) {
                        try checkCancellation()
                        let reason: String
                        switch hit.trigger {
                        case .verificationRequired: reason = "verification required"
                        case .quotaExhausted(let hint): reason = "quota reached" + (hint.map { " (resets in \($0))" } ?? "")
                        }
                        let pct = target.effectiveQuotaPercentage(forModelHint: monitor.session.model)
                        reload = "\(reason) on \(active.email) → switched to \(target.email) (\(pct)%) · resuming…"
                        autoContinue = monitor.session.conversation != nil && env["OPENAG_NO_AUTO_CONTINUE"] != "1"
                    }
                } catch {
                    try checkCancellation()
                    let now = Date().timeIntervalSince1970
                    if now - rotation.lastNotice > 30 {
                        rotation.lastNotice = now
                        terminal.banner("could not auto-rotate: \(error.localizedDescription)")
                    }
                }
            }
            if let reload {
                try checkCancellation()
                child.stop()
                try checkCancellation()
                terminal.banner(reload)
                session = monitor.session; seen = monitor.seen
                currentArgs = CLIWrapperArgBuilder.buildResumeArguments(originalArgs: args, conversationId: session.conversation,
                    autoContinuePrompt: autoContinue ? "Continue from where you left off." : nil,
                    overrideModel: session.model, overrideEffort: session.effort, overrideMode: session.mode)
                try checkCancellation()
                shouldRespawn = true
                break
            }
        }
        if !shouldRespawn { return child.code ?? 1 }
        // The per-iteration defer restores termios and stdout flags before any replacement lock wait.
    }
}

// MARK: - Wrapper commands

private func resolveRealAgyPath() -> String? {
    let fm = FileManager.default
    var size = UInt32(PATH_MAX)
    var buffer = [CChar](repeating: 0, count: Int(size))
    let own = _NSGetExecutablePath(&buffer, &size) == 0 ? String(decoding: buffer.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }, as: UTF8.self) : CommandLine.arguments[0]
    let ownPath = URL(fileURLWithPath: own).resolvingSymlinksInPath().path
    func valid(_ path: String) -> Bool {
        fm.isExecutableFile(atPath: path) && URL(fileURLWithPath: path).resolvingSymlinksInPath().path != ownPath
    }
    if let override = env["OPENAG_AGY_PATH"], valid(override) { return override }
    if let discovered = SystemOps.discoverPath(for: .agy, customPath: nil), valid(discovered) { return discovered }
    return [fm.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin/agy").path,
            "/opt/homebrew/bin/agy", "/usr/local/bin/agy"].first(where: valid)
}

private func runMain() throws -> Int32 {
    try signals.install()
    let args = Array(CommandLine.arguments.dropFirst())
    if args.count == 1 {
        switch args[0] {
        case "--wrapper-status":
            let snapshot = try CLICredentialStore.globalSnapshot(homeDirectory: home, timeout: 3, isCancelled: cancelled)
            let accounts = try store.loadForCLI(isCancelled: cancelled).accounts
            let active = accounts.first { $0.token.refreshToken == snapshot.credential?.refreshToken }?.email ?? "unknown"
            print("Open AGManager Auto-Rotate PTY Wrapper")
            print("  Helper:       \(terminalSafe(CommandLine.arguments[0]))")
            print("  Real agy:     \(terminalSafe(resolveRealAgyPath() ?? "not found"))")
            print("  Shell hook:   \(CLIShellWrapperInstaller.isShellIntegrationInstalled() ? "installed" : "not installed")")
            print("  Active CLI:   \(terminalSafe(active))")
            print("  Pool health:  \(accounts.filter(\.isHealthyForUse).count)/\(accounts.count) healthy enabled account(s)")
            return 0
        case "--wrapper-install":
            let helper = FileManager.default.isExecutableFile(atPath: CLIShellWrapperInstaller.defaultHelperPath)
                ? CLIShellWrapperInstaller.defaultHelperPath : URL(fileURLWithPath: CommandLine.arguments[0]).resolvingSymlinksInPath().path
            try CLIShellWrapperInstaller.install(helperPath: helper)
            print("Installed Open AGManager Auto-Rotate wrapper. Restart your terminal.")
            return 0
        case "--wrapper-uninstall":
            try CLIShellWrapperInstaller.uninstall()
            print("Removed Open AGManager Auto-Rotate wrapper.")
            return 0
        default: break
        }
    }
    guard let path = resolveRealAgyPath() else { warn("could not find real `agy` binary"); return 127 }
    return try supervise(path: path, args: args)
}

do {
    let result = try runMain()
    exit(signals.termination.readSignal().map { 128 + $0 } ?? result)
} catch {
    if let sig = signals.termination.readSignal() { exit(128 + sig) }
    warn(error.localizedDescription)
    exit(1)
}
