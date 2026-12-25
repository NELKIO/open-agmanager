import Darwin
import Foundation
import OpenAGCore

// MARK: - Cancellation & Lock Helpers

private nonisolated(unsafe) var gReceivedSignal: Int32 = 0

private func installSignalForwarding() {
    let handler: @convention(c) (Int32) -> Void = { sig in
        gReceivedSignal = sig
    }
    // Ensure child status is retained until this process reaps it, even when the caller ignored SIGCHLD.
    signal(SIGCHLD, SIG_DFL)
    signal(SIGINT, handler)
    signal(SIGTERM, handler)
    signal(SIGHUP, handler)
    signal(SIGPIPE, SIG_IGN)
    // Ignore SIGTTOU/SIGTTIN in the wrapper so tcsetpgrp handoff/restore never stops agy-pool itself.
    signal(SIGTTOU, SIG_IGN)
    signal(SIGTTIN, SIG_IGN)
}

private func waitStatusIsStopped(_ status: Int32) -> Bool {
    (status & 0x7F) == 0x7F
}

private func waitStatusStopSignal(_ status: Int32) -> Int32 {
    (status >> 8) & 0xFF
}

private func isProcessAlive(_ pid: pid_t) -> Bool {
    guard pid > 1 else { return false }
    if kill(pid, 0) == 0 { return true }
    return errno == EPERM
}

/// The unreaped group leader pins the PGID. Never signal historical descendants or a reaped PID.
private func cancelAndReap(_ pid: pid_t, signal: Int32) {
    guard pid > 1 else { return }
    _ = kill(-pid, signal)
    _ = kill(-pid, SIGCONT)
    let deadline = DispatchTime.now() + 2.5
    while DispatchTime.now() < deadline {
        var info = siginfo_t()
        let rc = waitid(P_PID, id_t(pid), &info, WNOHANG | WNOWAIT | WEXITED)
        if rc < 0 && errno == ECHILD { return }
        if rc == 0 && info.si_pid == pid { break }
        usleep(40_000)
    }
    _ = kill(-pid, SIGKILL)
    while waitpid(pid, nil, 0) < 0 && errno == EINTR {}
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

private func makeAccountStore() -> AccountStore {
    if let custom = ProcessInfo.processInfo.environment["OPENAG_ACCOUNTS_PATH"]?.trimmingCharacters(in: .whitespacesAndNewlines),
       !custom.isEmpty {
        return AccountStore(fileURL: URL(fileURLWithPath: custom))
    }
    return AccountStore()
}

/// Non-secret crash indicator. Never assume a backup belongs to the current login.
private let stagingMarker = SystemOps.appSupportDirectory.appendingPathComponent(".agy-pool-in-progress")

/// Legacy backups have no staged identity. Replaying one could overwrite an unrelated, newer login.
private func checkLegacyBackupLocked() throws {
    let path = SystemOps.appSupportDirectory.appendingPathComponent(".agy-pool-orig-keychain").path
    for path in [path, stagingMarker.path] {
        var st = stat()
        guard lstat(path, &st) < 0 && errno == ENOENT else {
            throw CLICredentialError.securityFailed("interrupted launch; verify or reselect the active CLI login before removing \(path)")
        }
    }
}

private func tokenFileData(_ url: URL) throws -> Data? {
    do { return try Data(contentsOf: url) }
    catch CocoaError.fileReadNoSuchFile { return nil }
}

/// Undo only a write attributable to the selected account. A missing original must stay missing.
private func restoreTokenFile(_ url: URL, original: Data?, selected: ManagedAccount, duringHandshake: Bool = false) throws {
    let current = try tokenFileData(url)
    guard current != original else { return }
    if let current {
        guard let text = String(data: current, encoding: .utf8),
              let snapshot = try? CLICredentialStore.parseCredentialPayload(text) else {
            throw CLICredentialError.invalidPayload("Cannot verify the CLI token file")
        }
        guard snapshot.refreshToken == selected.token.refreshToken else { return }
    } else if !duringHandshake {
        // A later logout must not resurrect the original file.
        return
    }
    if let original {
        try SystemOps.atomicReplace(path: url.path, data: original, mode: 0o600)
    } else {
        try FileManager.default.removeItem(at: url)
    }
}

private func credentialExpiry(_ json: String) -> Int64 {
    guard let root = try? JSONSerialization.jsonObject(with: Data(json.utf8)) as? [String: Any] else { return 0 }
    let token = root["token"] as? [String: Any] ?? root
    if let expiry = token["expiry"] as? String, let date = QuotaFormatting.parseISO8601(expiry) {
        return Int64(date.timeIntervalSince1970)
    }
    let expiry = token["expiry_date"] as? Int64 ?? 0
    return expiry > 10_000_000_000 ? expiry / 1000 : expiry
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

private func fetchFreshQuota(_ account: ManagedAccount) async -> ManagedAccount? {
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
        // Leave the cached entry alone on transient network failure.
        return nil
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

    let refreshed = AGYPoolRefresh.collect(toRefresh, timeout: 7, refresh: fetchFreshQuota)
    guard !refreshed.isEmpty else { return accounts }

    if let merged = try? store.mergeExisting(refreshed) {
        return merged.accounts
    }
    let byId = Dictionary(refreshed.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })
    return accounts.map { byId[$0.id] ?? $0 }
}

// MARK: - Concurrent Isolated Multi-Account Spawn (POSIX flock + Keychain + Leases)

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
    installSignalForwarding()

    // Pre-validate & pre-refresh token OUTSIDE flock so network calls never block sibling parallel spawns.
    // For dynamic selectors (`auto`/`pro`/`trial`), final lease-aware selection happens inside flock below
    // so simultaneous parallel calls deterministically spread across different accounts!
    let lowerSel = selector.lowercased()
    let isDynamicSelector = (lowerSel == "auto" || lowerSel == "pro" || lowerSel == "auto:pro" || lowerSel == "trial" || lowerSel == "auto:trial")

    let candidates: [ManagedAccount]
    if !isDynamicSelector {
        switch AGYPoolSelector.selectAccount(selector: selector, from: accounts, modelHint: modelHint) {
        case .success(let acc):
            candidates = [acc]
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
        let tierFiltered: [ManagedAccount]
        if lowerSel == "pro" || lowerSel == "auto:pro" {
            tierFiltered = accounts.filter(\.isPaidNonTrial)
        } else if lowerSel == "trial" || lowerSel == "auto:trial" {
            tierFiltered = accounts.filter(\.isTrialSubscription)
        } else {
            tierFiltered = accounts
        }
        candidates = tierFiltered.filter { $0.isHealthyForUse && $0.supportsModel(modelHint) }
    }
    let now = Int64(Date().timeIntervalSince1970)
    let expiring = candidates.filter { acc in
        let exp = acc.token.expiryTimestamp > 10_000_000_000 ? acc.token.expiryTimestamp / 1000 : acc.token.expiryTimestamp
        return acc.token.accessToken.isEmpty || exp <= now + 1800
    }
    let refreshed = AGYPoolRefresh.collect(expiring, timeout: 6) { account in
        guard let token = try? await GoogleAPIClient.refreshAccessToken(refreshToken: account.token.refreshToken) else { return nil }
        var copy = account
        copy.token = token
        return copy
    }
    for account in refreshed {
        _ = try? store.updateToken(accountId: account.id, email: account.email, token: account.token)
    }
    let byId = Dictionary(refreshed.map { ($0.id, $0) }, uniquingKeysWith: { _, latest in latest })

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
        guard fm.createFile(atPath: u.path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            fputs("agy-pool: cannot create authentication log\n", stderr)
            return 1
        }
        tempLogURL = u
        launchArgs = ["--log-file", u.path] + agyArgs
    }
    defer {
        if let u = tempLogURL {
            try? fm.removeItem(at: u)
        }
    }

    let monitorLogURL = tempLogURL ?? userProvidedLog.map { URL(fileURLWithPath: $0) }
    var logTailer: CLILogFileTailer?
    let myPID = getpid()

    // Only the handshake holds the global credential lock. Keep rollback data in memory.
    var targetAccount: ManagedAccount?
    var originalKeychain: String?
    var originalFile: Data?
    var launchGlobalOwner: CLICredentialStore.GlobalOwner?
    var originalWasLeased = false
    var spawnedPID: pid_t = -1
    var authenticatedEmail: String? = nil
    var conversationId: String? = nil
    var status: Int32 = 0
    var childExitedEarly = false
    var setupError: (code: Int32, message: String)? = nil

    // Detect if agy-pool currently owns the foreground controlling TTY so interactive `agy-pool run`
    // can hand terminal control to the isolated child process group without freezing on SIGTTIN/SIGTTOU.
    let myPgrp = getpgrp()
    let interactive = !CLIWrapperArgBuilder.shouldPassthrough(args: agyArgs, isTTY: true, env: [:])
    var transferredTTY = false

    func restoreForegroundTTYIfNeeded() {
        if transferredTTY {
            let foreground = tcgetpgrp(STDIN_FILENO)
            if foreground == spawnedPID || foreground == 0 {
                _ = tcsetpgrp(STDIN_FILENO, myPgrp)
            }
            transferredTTY = false
        }
    }
    defer { restoreForegroundTTYIfNeeded() }

    func launchLocked() throws {
        try checkLegacyBackupLocked()

        if gReceivedSignal != 0 {
            setupError = (128 + gReceivedSignal, "")
            return
        }

        // Load latest accounts under the lock and merge fresher pre-refreshed access tokens before selection
        let disk = try store.loadChecked()
        let liveAccounts: [ManagedAccount] = disk.accounts.map { acc in
            var merged = acc
            if let pre = byId[acc.id],
               pre.token.refreshToken == acc.token.refreshToken,
               !pre.token.accessToken.isEmpty,
               (acc.token.accessToken.isEmpty || pre.token.normalizedExpiryTimestamp > acc.token.normalizedExpiryTimestamp) {
                merged.token = pre.token
            }
            return merged
        }

        let liveCounts = AGYPoolLeaseStore.activeCounts()
        let selected: ManagedAccount
        switch AGYPoolSelector.selectAccount(selector: selector, from: liveAccounts, modelHint: modelHint, activeLeaseCounts: liveCounts) {
        case .success(let acc):
            selected = acc
        case .failure(let err):
            setupError = (1, "agy-pool: \(err.localizedDescription)")
            return
        }
        // nil means a verified missing item, never a read or validation failure.
        let original = try CLICredentialStore.snapshotKeychainSecret()
        originalKeychain = original
        launchGlobalOwner = try CLICredentialStore.readGlobalOwnerLocked()
        if let original, let owner = launchGlobalOwner {
            // A sibling may have refreshed its pooled token before we acquired the lock.
            let json = try CLICredentialStore.decodeGoKeyringValue(original)
            let token = try CLICredentialStore.parseCredentialPayload(json).refreshToken
            originalWasLeased = token != owner.refreshToken && liveAccounts.contains {
                $0.token.refreshToken == token && liveCounts[$0.id, default: 0] > 0
            }
        }
        originalFile = try tokenFileData(tokenFileURL)
        let staged = CLICredentialStore.encodeGoKeyringValue(try CLICredentialStore.buildKeyringJSONPayload(token: selected.token))
        let markerFD = open(stagingMarker.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, 0o600)
        guard markerFD >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        close(markerFD)
        var rollbackFailed = false
        targetAccount = selected
        AGYPoolLeaseStore.register(pid: myPID, accountId: selected.id)
        defer {
            func stopFailedLaunch() {
                if setupError != nil, spawnedPID > 1, !childExitedEarly {
                    cancelAndReap(spawnedPID, signal: SIGTERM)
                    childExitedEarly = true
                }
                if setupError != nil {
                    restoreForegroundTTYIfNeeded()
                }
            }
            func restoreKeychain() throws {
                let current = try CLICredentialStore.snapshotKeychainSecret()
                guard current != original else { return }
                if let current, current != staged {
                    let payload = try CLICredentialStore.decodeGoKeyringValue(current)
                    guard try CLICredentialStore.parseCredentialPayload(payload).refreshToken == selected.token.refreshToken else {
                        throw CLICredentialError.securityFailed("CLI login changed during launch")
                    }
                }
                try CLICredentialStore.restoreKeychainSecret(original)
            }
            stopFailedLaunch()
            do {
                try restoreKeychain()
            } catch {
                // A failed read or write may be transient. Recheck ownership before one final rollback attempt.
                do {
                    try restoreKeychain()
                } catch {
                    rollbackFailed = true
                    setupError = (1, "agy-pool: could not restore the original Keychain credential; verify the active CLI login")
                    stopFailedLaunch()
                }
            }
            do {
                try restoreTokenFile(tokenFileURL, original: originalFile, selected: selected, duringHandshake: true)
            } catch {
                rollbackFailed = true
                setupError = (1, "agy-pool: credential restoration failed; verify the active CLI login and token file")
                stopFailedLaunch()
            }
            if !rollbackFailed && unlink(stagingMarker.path) != 0 {
                fputs("agy-pool: failed to remove credential staging marker\n", stderr)
            }
            if setupError != nil { AGYPoolLeaseStore.unregister(pid: myPID) }
        }

        do {
            try CLICredentialStore.writeKeychainOnly(encodedValue: staged)
        } catch {
            setupError = (1, "agy-pool: failed to stage Keychain token")
            return
        }
        if gReceivedSignal != 0 {
            setupError = (128 + gReceivedSignal, "")
            return
        }

        var attr: posix_spawnattr_t?
        guard posix_spawnattr_init(&attr) == 0 else {
            setupError = (127, "agy-pool: failed to initialize spawn attributes")
            return
        }
        defer { posix_spawnattr_destroy(&attr) }
        var defSignals = sigset_t()
        sigemptyset(&defSignals)
        sigaddset(&defSignals, SIGPIPE)
        sigaddset(&defSignals, SIGINT)
        sigaddset(&defSignals, SIGTERM)
        sigaddset(&defSignals, SIGHUP)
        sigaddset(&defSignals, SIGTTOU)
        sigaddset(&defSignals, SIGTTIN)
        sigaddset(&defSignals, SIGTSTP)
        let ownsForegroundTTY = isatty(STDIN_FILENO) == 1 && tcgetpgrp(STDIN_FILENO) == myPgrp
        let handOffTTY = interactive && ownsForegroundTTY
        var flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_SETSIGDEF)
        if handOffTTY { flags |= Int16(POSIX_SPAWN_START_SUSPENDED) }
        guard posix_spawnattr_setsigdefault(&attr, &defSignals) == 0,
              posix_spawnattr_setflags(&attr, flags) == 0,
              posix_spawnattr_setpgroup(&attr, 0) == 0 else {
            setupError = (127, "agy-pool: failed to configure an isolated process group")
            return
        }

        var cArgs: [UnsafeMutablePointer<CChar>?] = [strdup(realAgyPath)]
        for a in launchArgs { cArgs.append(strdup(a)) }
        cArgs.append(nil)

        var pid: pid_t = -1
        logTailer = monitorLogURL.map { CLILogFileTailer(url: $0, startAtEnd: true) }
        let rc = posix_spawn(&pid, realAgyPath, nil, &attr, &cArgs, environ)
        for ptr in cArgs { if let ptr { free(ptr) } }

        if rc != 0 || pid <= 1 {
            setupError = (127, "agy-pool: failed to launch \(realAgyPath) (errno \(rc))")
            return
        }

        spawnedPID = pid
        if handOffTTY {
            guard tcgetpgrp(STDIN_FILENO) == myPgrp, tcsetpgrp(STDIN_FILENO, spawnedPID) == 0 else {
                setupError = (1, "agy-pool: failed to transfer foreground terminal")
                return
            }
            transferredTTY = true
            _ = kill(spawnedPID, SIGCONT)
        }
        let handshakeDeadline = DispatchTime.now() + 6.0
        while DispatchTime.now() < handshakeDeadline {
            if let sig = logTailer?.poll() {
                if let e = sig.authenticatedEmail { authenticatedEmail = e }
                if let c = sig.conversationId { conversationId = c }
            }
            if authenticatedEmail != nil || gReceivedSignal != 0 { break }
            let w = waitpid(spawnedPID, &status, WNOHANG | WUNTRACED)
            if w == spawnedPID {
                if waitStatusIsStopped(status) {
                    let stopSig = waitStatusStopSignal(status)
                    setupError = (1, "agy-pool: child stopped with signal \(stopSig) waiting for terminal; pass -p for background runs")
                    break
                }
                childExitedEarly = true
                if let final = logTailer?.poll() {
                    authenticatedEmail = final.authenticatedEmail
                    conversationId = final.conversationId ?? conversationId
                }
                break
            } else if w < 0 && errno == ECHILD {
                childExitedEarly = true
                if let final = logTailer?.poll() {
                    authenticatedEmail = final.authenticatedEmail
                    conversationId = final.conversationId ?? conversationId
                }
                break
            }
            usleep(20_000)
        }
        if setupError == nil {
            if gReceivedSignal != 0 {
                setupError = (128 + gReceivedSignal, "")
            } else if authenticatedEmail?.caseInsensitiveCompare(selected.email) != .orderedSame {
                setupError = (1, "agy-pool: failed to confirm authentication as the selected account")
            }
        }
    }

    do {
        try CLICredentialStore.withKeychainLock(launchLocked)
    } catch {
        fputs("agy-pool: cannot safely prepare CLI credentials: \(error.localizedDescription)\n", stderr)
        return 1
    }
    if let err = setupError {
        if !err.message.isEmpty { fputs("\(err.message)\n", stderr) }
        return err.code
    }
    guard let chosenAccount = targetAccount, spawnedPID > 0 else {
        return 1
    }

    let launchLastUsed = Int64(Date().timeIntervalSince1970)
    _ = try? store.updateToken(accountId: chosenAccount.id, email: chosenAccount.email,
                               token: chosenAccount.token, lastUsed: launchLastUsed)

    // Outside the lock, only this loop may signal or reap the process group leader.
    if !childExitedEarly {
        while true {
            if gReceivedSignal != 0 {
                cancelAndReap(spawnedPID, signal: gReceivedSignal)
                break
            }
            let w = waitpid(spawnedPID, &status, WNOHANG | WUNTRACED)
            if w == spawnedPID {
                if waitStatusIsStopped(status) {
                    let stopSig = waitStatusStopSignal(status)
                    if stopSig == SIGTSTP || stopSig == SIGTTIN || stopSig == SIGTTOU {
                        restoreForegroundTTYIfNeeded()
                        signal(SIGTSTP, SIG_DFL)
                        _ = kill(0, SIGTSTP)
                        if gReceivedSignal != 0 {
                            cancelAndReap(spawnedPID, signal: gReceivedSignal)
                            break
                        }
                        if interactive && tcgetpgrp(STDIN_FILENO) == myPgrp && tcsetpgrp(STDIN_FILENO, spawnedPID) == 0 {
                            transferredTTY = true
                        }
                        _ = kill(-spawnedPID, SIGCONT)
                        continue
                    }
                    fputs("agy-pool: child stopped unexpectedly (signal \(stopSig)); terminating\n", stderr)
                    cancelAndReap(spawnedPID, signal: SIGTERM)
                    status = (128 + stopSig) << 8
                    break
                }
                break
            }
            if w < 0 && errno == ECHILD { break }
            if conversationId == nil, let c = logTailer?.poll()?.conversationId { conversationId = c }
            usleep(80_000)
        }
    }
    restoreForegroundTTYIfNeeded()

    do {
        try CLICredentialStore.withKeychainLock {
            AGYPoolLeaseStore.unregister(pid: myPID)
            // A different Keychain identity may be an external login. Never touch either destination then.
            let accounts = try store.loadChecked().accounts
            let globalOwner = try CLICredentialStore.readGlobalOwnerLocked()
            let selectedToken = chosenAccount.token.refreshToken
            guard globalOwner?.refreshToken != selectedToken,
                  AGYPoolLeaseStore.activeCounts()[chosenAccount.id, default: 0] == 0,
                  let current = try CLICredentialStore.snapshotKeychainSecret(),
                  try CLICredentialStore.parseCredentialPayload(CLICredentialStore.decodeGoKeyringValue(current)).refreshToken == selectedToken
            else { return }

            let restoreOwner = originalWasLeased || globalOwner?.generation != launchGlobalOwner?.generation
            let originalJSON = try originalKeychain.map(CLICredentialStore.decodeGoKeyringValue)
            let original = try originalJSON.map(CLICredentialStore.parseCredentialPayload)
            let target = restoreOwner ? globalOwner?.refreshToken : original?.refreshToken
            guard target != selectedToken else { return }
            let freshest = accounts.lazy.map(\.token).filter { $0.refreshToken == target && !$0.accessToken.isEmpty }
                .max { $0.normalizedExpiryTimestamp < $1.normalizedExpiryTimestamp }
            var secret = originalKeychain
            var file = originalFile
            if let freshest, restoreOwner || original?.accessToken?.isEmpty != false
                || freshest.normalizedExpiryTimestamp > (originalJSON.map(credentialExpiry) ?? 0) {
                let json = try CLICredentialStore.buildKeyringJSONPayload(token: freshest)
                secret = CLICredentialStore.encodeGoKeyringValue(json)
                if restoreOwner || file != nil { file = Data(json.utf8) }
            } else if restoreOwner {
                // The new global account is missing or unreadable; never replay launch-time credentials.
                throw CLICredentialError.securityFailed("Cannot resolve current CLI owner")
            }
            try CLICredentialStore.restoreKeychainSecret(secret)
            try restoreTokenFile(tokenFileURL, original: file, selected: chosenAccount)
        }
    } catch {
        fputs("agy-pool: post-exit credential check failed; verify the active CLI login\n", stderr)
        return gReceivedSignal == 0 ? 1 : 128 + gReceivedSignal
    }
    if let c = logTailer?.poll()?.conversationId { conversationId = c }

    let exitCode: Int32 = {
        if gReceivedSignal != 0 { return 128 + gReceivedSignal }
        return (status & 0x7F) == 0 ? ((status >> 8) & 0xFF) : (128 + (status & 0x7F))
    }()

    // If `agy` failed (e.g. hit 429 quota), refresh just this account's quota so subsequent `agy-pool ls`/`run auto`
    // immediately see the updated remaining percentage.
    if exitCode != 0 && gReceivedSignal == 0 {
        let updated = AGYPoolRefresh.collect([chosenAccount], timeout: 3, refresh: fetchFreshQuota)
        if !updated.isEmpty { _ = try? store.mergeExisting(updated) }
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
        let currentCredSnap = CLICredentialStore.readCurrentCLICredentials()
        let forceRefresh = rest.contains("--refresh") || rest.contains("-r")
        let cachedOnly = rest.contains("--cached") || rest.contains("-c")
        guard let loaded = try? store.loadChecked().accounts else {
            fputs("agy-pool: cannot read accounts file\n", stderr); return 1
        }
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
        guard let loaded = try? store.loadChecked().accounts else {
            fputs("agy-pool: cannot read accounts file\n", stderr); return 1
        }
        let accounts = refreshAccountsIfNeeded(store: store, accounts: loaded, forceRefresh: false, cachedOnly: cachedOnly, staleThresholdSeconds: 20)
        let leaseCounts = AGYPoolLeaseStore.activeCounts()
        switch AGYPoolSelector.selectAccount(selector: selector, from: accounts, modelHint: modelArg, activeLeaseCounts: leaseCounts) {
        case .success(let acc):
            let caps = AGYPoolFormatter.capabilityTag(for: acc)
            let pct = acc.quota == nil ? "?" : "\(acc.effectiveQuotaPercentage(forModelHint: modelArg))%"
            print("\(acc.email) \(caps) \(pct)")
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
        guard let loaded = try? store.loadChecked().accounts else {
            fputs("agy-pool: cannot read accounts file\n", stderr); return 1
        }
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
