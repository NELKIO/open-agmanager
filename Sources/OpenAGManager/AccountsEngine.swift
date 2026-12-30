import Foundation
import AppKit
import OpenAGCore

// Both sign-in flows use the same serialized listener lifecycle, including cancel/restart.
extension OAuthLoopbackServer {
    private static let lifecycle = DispatchQueue(label: "OpenAGManager.oauth.lifecycle")

    func startInBackground() async throws {
        try await withCheckedThrowingContinuation { (reply: CheckedContinuation<Void, Error>) in
            Self.lifecycle.async { reply.resume(with: Result { try self.start() }) }
        }
    }

    func stopInBackground() {
        Self.lifecycle.async { self.stop() }
    }

    static func drainLifecycle() async {
        await withCheckedContinuation { reply in lifecycle.async { reply.resume() } }
    }
}

@MainActor
final class AccountsEngine: ObservableObject {
    @Published var accounts: [ManagedAccount] = []
    @Published var activeCLIRefreshToken: String?
    @Published var transientRefreshErrors: [String: String] = [:]
    @Published var refreshingIds: Set<String> = []
    @Published var warmingUpIds: Set<String> = []
    @Published var verifyingIds: Set<String> = []
    @Published var isRefreshingAll: Bool = false
    @Published var isWarmingUpAll: Bool = false
    @Published var isSwitchingId: String?
    @Published var isSigningIn: Bool = false
    @Published var pendingOAuthURL: String? = nil
    @Published var pendingOAuthCopyOnly: Bool = false
    @Published private(set) var isAutoRotateWrapperInstalled = false
    @Published private(set) var checkingWrapper = false

    private let store: AccountStore
    private var transactionTail: Task<Void, Never>?

    // Order file operations AND publication. A slow read cannot publish over a later write.
    @discardableResult
    private func transaction<T: Sendable>(
        _ work: @escaping @Sendable (AccountStore) throws -> (AccountsDatabase, T)
    ) async throws -> T {
        let previous = transactionTail
        let next = Task { [store] in
            await previous?.value
            let (db, result) = try await Task.detached { try work(store) }.value
            setSortedAccounts(db.accounts)
            return result
        }
        transactionTail = Task { _ = await next.result }
        return try await next.value
    }

    private enum Conflict: LocalizedError {
        case credentialChanged
        var errorDescription: String? { "The account or CLI credential was removed or superseded. Retry with the current account." }
    }
    private let autoRefreshEnabled: Bool
    private let logSink: (LogLevel, String) -> Void
    private var activeOAuthServer: OAuthLoopbackServer?
    private var activeOAuthSessionId: UUID?
    private var activeCLIDetectionGeneration: Int = 0
    private nonisolated(unsafe) var autoRefreshTask: Task<Void, Never>?
    private nonisolated(unsafe) var defaultCenterTokens: [NSObjectProtocol] = []
    private nonisolated(unsafe) var workspaceCenterTokens: [NSObjectProtocol] = []
    private nonisolated(unsafe) var darwinObserverRegistered: Bool = false
    private var lastRefreshCompletedAt: Date?
    private var pendingImportRefreshes: Set<String> = []
    var onAccountsChanged: (([ManagedAccount]) -> Void)?

    /// Background periodic quota refresh interval for all accounts (10 minutes).
    static let periodicRefreshIntervalSeconds: TimeInterval = 600
    /// Lightweight background refresh interval for only the active CLI account (keeps menu bar % fresh).
    static let activeAccountRefreshIntervalSeconds: TimeInterval = 120
    /// Minimum age before foreground/window-focus triggers an automatic refresh.
    static let focusRefreshMinIntervalSeconds: TimeInterval = 45

    init(
        store: AccountStore = AccountStore(),
        autoLoad: Bool = true,
        logSink: @escaping (LogLevel, String) -> Void
    ) {
        self.store = store
        self.autoRefreshEnabled = autoLoad
        self.logSink = logSink
        if autoLoad {
            checkingWrapper = true
            Task { [weak self] in
                let installed = await Task.detached { CLIShellWrapperInstaller.isShellIntegrationInstalled() }.value
                self?.isAutoRotateWrapperInstalled = installed
                self?.checkingWrapper = false
            }
            Task { [weak self] in
                await self?.loadInitial()
                self?.startAutoRefresh()
            }
        }
    }

    deinit {
        autoRefreshTask?.cancel()
        for token in defaultCenterTokens {
            NotificationCenter.default.removeObserver(token)
        }
        for token in workspaceCenterTokens {
            NSWorkspace.shared.notificationCenter.removeObserver(token)
        }
        if darwinObserverRegistered {
            let center = CFNotificationCenterGetDarwinNotifyCenter()
            CFNotificationCenterRemoveObserver(
                center,
                Unmanaged.passUnretained(self).toOpaque(),
                CFNotificationName(CLIShellWrapperInstaller.darwinAccountChangedNotification as CFString),
                nil
            )
        }
    }

    private func startAutoRefresh() {
        // 1. Immediate startup refresh + 2-minute active-account tick & 10-minute full pool refresh
        autoRefreshTask?.cancel()
        autoRefreshTask = Task { [weak self] in
            if let self, !self.accounts.isEmpty {
                await self.refreshAllQuotas(reason: "startup")
            }
            let tickNs = UInt64(Self.activeAccountRefreshIntervalSeconds * 1_000_000_000)
            while !Task.isCancelled {
                try? await Task.sleep(nanoseconds: tickNs)
                guard !Task.isCancelled, let self else { break }
                let fullRefreshDue: Bool = {
                    guard let last = self.lastRefreshCompletedAt else { return true }
                    return Date().timeIntervalSince(last) >= (Self.periodicRefreshIntervalSeconds - 15)
                }()
                if fullRefreshDue {
                    await self.refreshAllQuotasIfStale(
                        minInterval: Self.periodicRefreshIntervalSeconds - 15,
                        reason: "auto (10m)"
                    )
                } else {
                    await self.refreshActiveCLIAccountIfStale(
                        minInterval: Self.activeAccountRefreshIntervalSeconds - 15
                    )
                }
            }
        }

        // 2. Refresh when user focuses / returns to the app
        let activeToken = NotificationCenter.default.addObserver(
            forName: NSApplication.didBecomeActiveNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                await self?.refreshAllQuotasIfStale(
                    minInterval: Self.focusRefreshMinIntervalSeconds,
                    reason: "app active"
                )
            }
        }
        defaultCenterTokens.append(activeToken)

        // 3. Refresh after macOS wakes from sleep (allow brief settle delay for Wi-Fi / VPN reconnect)
        let wakeToken = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                try? await Task.sleep(nanoseconds: 3_500_000_000)
                await self?.refreshAllQuotasIfStale(minInterval: 20, reason: "wake")
            }
        }
        workspaceCenterTokens.append(wakeToken)

        // 4. Live sync when `agy-pty` auto-rotates accounts in a terminal window
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        // Never dereference a potentially deallocated observer pointer in a Darwin callback.
        defaultCenterTokens.append(NotificationCenter.default.addObserver(
            forName: Notification.Name("OpenAGManager.cliAccountRotated"), object: nil, queue: .main
        ) { [weak self] _ in
            MainActor.assumeIsolated { self?.handleExternalCLIAccountRotation() }
        })
        CFNotificationCenterAddObserver(
            center,
            Unmanaged.passUnretained(self).toOpaque(),
            { _, _, _, _, _ in
                DispatchQueue.main.async {
                    NotificationCenter.default.post(name: Notification.Name("OpenAGManager.cliAccountRotated"), object: nil)
                }
            },
            CLIShellWrapperInstaller.darwinAccountChangedNotification as CFString,
            nil,
            .deliverImmediately
        )
        darwinObserverRegistered = true
    }

    private func handleExternalCLIAccountRotation() {
        Task { await loadInitial(importIfEmpty: false) }
    }

    func toggleAutoRotateWrapper() {
        guard !checkingWrapper else { return }
        checkingWrapper = true
        Task {
            defer { checkingWrapper = false }
            do {
                isAutoRotateWrapperInstalled = try await Task.detached {
                    if CLIShellWrapperInstaller.isShellIntegrationInstalled() {
                        try CLIShellWrapperInstaller.uninstall()
                        return false
                    }
                    let bundled = Bundle.main.bundleURL.appendingPathComponent("Contents/Helpers/agy-pty").path
                    let helper = FileManager.default.isExecutableFile(atPath: bundled) ? bundled : CLIShellWrapperInstaller.defaultHelperPath
                    try CLIShellWrapperInstaller.install(helperPath: helper)
                    return true
                }.value
                logSink(.success, isAutoRotateWrapperInstalled
                    ? "Installed agy Auto-Rotate wrapper. Open a new terminal or run `source ~/.zshrc`."
                    : "Removed agy Auto-Rotate wrapper.")
            } catch {
                logSink(.error, "Failed to update agy Auto-Rotate wrapper: \(error.localizedDescription)")
            }
        }
    }

    func refreshAllQuotasIfStale(minInterval: TimeInterval = AccountsEngine.focusRefreshMinIntervalSeconds, reason: String = "auto") async {
        guard autoRefreshEnabled else { return }
        await refreshActiveCLIDetectionAsync()
        guard !accounts.isEmpty, !isRefreshingAll else { return }
        if let last = lastRefreshCompletedAt, Date().timeIntervalSince(last) < minInterval {
            return
        }
        await refreshAllQuotas(reason: reason)
    }

    /// Quietly refreshes only the currently active CLI account if its quota timestamp is stale,
    /// keeping the menu bar tray percentage up to date without polling idle accounts.
    func refreshActiveCLIAccountIfStale(minInterval: TimeInterval = AccountsEngine.activeAccountRefreshIntervalSeconds - 15) async {
        guard autoRefreshEnabled else { return }
        await refreshActiveCLIDetectionAsync()
        guard !isRefreshingAll, !isWarmingUpAll, isSwitchingId == nil else { return }
        guard let active = activeCLIAccount,
              !refreshingIds.contains(active.id),
              !warmingUpIds.contains(active.id),
              !verifyingIds.contains(active.id) else { return }
        let hasErrorState = (active.lastError != nil || transientRefreshErrors[active.id] != nil)
        if !hasErrorState, let lastUpdated = active.quota?.lastUpdated {
            let age = Date().timeIntervalSince1970 - TimeInterval(lastUpdated)
            if age < minInterval { return }
        }
        refreshingIds.insert(active.id)
        defer {
            refreshingIds.remove(active.id)
            retryPendingImport(for: active.id)
        }

        let outcome = await Self.fetchFreshAccountState(active)
        do { try await mergeRefreshes([outcome], expectedTokens: [active.id: active.token.refreshToken]) }
        catch { logSink(.error, "Active account save failed: \(error.localizedDescription)") }
    }

    private func setSortedAccounts(_ list: [ManagedAccount]) {
        let sorted = ManagedAccount.sortedForDisplay(list)
        let ids = Set(sorted.map(\.id))
        transientRefreshErrors = transientRefreshErrors.filter { ids.contains($0.key) }
        pendingImportRefreshes.formIntersection(ids)
        self.accounts = sorted
        onAccountsChanged?(sorted)
    }

    func persistUpdatedToken(_ updated: ManagedAccount, expectedRefreshToken: String, expectedAccessToken: String? = nil) async {
        do {
            try await transaction { store in
                let commit = try store.updateTokenChecked(accountId: updated.id, email: updated.email, token: updated.token,
                    expectedRefreshToken: expectedRefreshToken, expectedAccessToken: expectedAccessToken)
                // Never feed an unchanged/conflicting disk snapshot back into the proxy cache.
                guard commit.committedTokenIDs.contains(updated.id) else { throw Conflict.credentialChanged }
                return (commit.database, ())
            }
        } catch {
            logSink(.error, "Could not persist refreshed token for \(updated.email): \(error.localizedDescription)")
        }
    }

    var activeCLIAccount: ManagedAccount? {
        guard let rt = activeCLIRefreshToken, !rt.isEmpty else { return nil }
        return accounts.first { $0.token.refreshToken == rt }
    }

    func isActiveInCLI(_ account: ManagedAccount) -> Bool {
        guard let rt = activeCLIRefreshToken, !rt.isEmpty else { return false }
        return account.token.refreshToken == rt
    }

    func loadInitial(importIfEmpty: Bool = true) async {
        do {
            let count = try await transaction { store in
                let db = try store.loadChecked()
                if importIfEmpty, db.accounts.isEmpty, FileManager.default.fileExists(atPath: AccountStore.defaultAntigravityToolsDir.path) {
                    let result = try store.importFromAntigravityTools()
                    return (try store.loadChecked(), result.imported)
                }
                return (db, 0)
            }
            if count > 0 { logSink(.success, "Imported \(count) account(s) from Antigravity Tools") }
            refreshActiveCLIDetection()
        } catch { logSink(.error, "Cannot read accounts.json: \(error.localizedDescription)") }
    }

    func logWarning(_ message: String) {
        logSink(.warning, message)
    }

    func refreshActiveCLIDetection() {
        Task { @MainActor [weak self] in
            await self?.refreshActiveCLIDetectionAsync()
        }
    }

    func refreshActiveCLIDetectionAsync() async {
        activeCLIDetectionGeneration += 1
        let gen = activeCLIDetectionGeneration
        let result = await Task.detached(priority: .utility) {
            CLICredentialStore.readCurrentCLICredentialsResult()
        }.value
        guard self.activeCLIDetectionGeneration == gen else { return }
        switch result {
        case .found(let snap):
            self.activeCLIRefreshToken = snap.refreshToken
        case .notFound:
            self.activeCLIRefreshToken = nil
        case .readFailed:
            // Keep previous detection on transient Keychain/lock read failures
            break
        }
    }

    private func mergeRefreshes(_ outcomes: [RefreshOutcome], expectedTokens: [String: String]) async throws {
        let commit = try await transaction { store in
            let rejected = Dictionary(outcomes.compactMap { outcome in
                outcome.rejectedAccessToken.map { (outcome.account.id, $0) }
            }, uniquingKeysWith: { first, _ in first })
            let commit = try store.mergeExistingChecked(outcomes.map(\.account), expectedRefreshTokens: expectedTokens,
                                                        expectedAccessTokens: rejected)
            guard !commit.matchedIDs.isEmpty else { throw Conflict.credentialChanged }
            return (commit.database, commit)
        }
        let savedByID = Dictionary(commit.database.accounts.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for outcome in outcomes {
            let fetched = outcome.account
            guard let saved = savedByID[fetched.id], saved.token.refreshToken == fetched.token.refreshToken,
                  (saved.quota?.lastUpdated ?? 0) <= (fetched.quota?.lastUpdated ?? 0) else { continue }
            transientRefreshErrors[saved.id] = outcome.transientError
        }
        if !commit.conflictedIDs.isEmpty { throw Conflict.credentialChanged }
    }

    private func upsertSignIn(_ outcome: RefreshOutcome) async throws {
        let db = try await transaction { store in
            let db = try store.upsert(outcome.account)
            return (db, db)
        }
        let key = outcome.account.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        if let saved = db.accounts.first(where: { $0.email.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == key }) {
            transientRefreshErrors[saved.id] = outcome.transientError
        }
    }

    private func isBusy(_ id: String) -> Bool {
        refreshingIds.contains(id) || warmingUpIds.contains(id) || verifyingIds.contains(id)
    }

    private func retryPendingImport(for id: String) {
        guard pendingImportRefreshes.remove(id) != nil else { return }
        Task { [weak self] in await self?.refreshAfterImport(for: id) }
    }

    private func refreshAfterImport(for id: String) async {
        if isBusy(id) {
            pendingImportRefreshes.insert(id)
        } else {
            await refreshQuota(for: id)
        }
    }

    // MARK: - Refresh Quota

    func refreshQuota(for accountId: String) async {
        guard let account = accounts.first(where: { $0.id == accountId }) else { return }
        guard !isBusy(accountId) else { return }
        refreshingIds.insert(accountId)
        defer {
            refreshingIds.remove(accountId)
            retryPendingImport(for: accountId)
        }

        logSink(.step, "Refreshing quota for \(account.email)…")
        let outcome = await Self.fetchFreshAccountState(account)
        let updated = outcome.account
        do {
            try await mergeRefreshes([outcome], expectedTokens: [account.id: account.token.refreshToken])
            if let err = outcome.transientError ?? updated.lastError {
                logSink(.warning, "\(account.email): \(err)")
            } else if updated.quota?.needsVerification == true {
                let tier = updated.tierBadgeText ?? "—"
                logSink(.warning, "\(account.email) [\(tier)]: Verification Required")
            } else {
                let tier = updated.tierBadgeText ?? "—"
                let groupsCount = updated.quota?.quotaGroups.count ?? 0
                let modelsCount = updated.quota?.models.count ?? 0
                logSink(.success, "\(account.email) [\(tier)]: \(groupsCount) group(s), \(modelsCount) model(s)")
            }
        } catch {
            logSink(.error, "Failed to save \(account.email): \(error.localizedDescription)")
        }
    }

    func warmUpAccount(for accountId: String, scope: GoogleAPIClient.WarmUpScope = .all) async {
        guard var account = accounts.first(where: { $0.id == accountId }) else { return }
        guard !isBusy(accountId) else { return }
        warmingUpIds.insert(accountId)
        defer {
            warmingUpIds.remove(accountId)
            retryPendingImport(for: accountId)
        }
        let originalToken = account.token
        let originalRT = originalToken.refreshToken

        let targets = GoogleAPIClient.warmUpTargets(for: account, scope: scope)
        let targetDesc = targets.map(\.groupLabel).joined(separator: " + ")
        logSink(.step, "Warming up \(account.email) (\(targetDesc))…")

        do {
            if account.token.isExpiredOrExpiringSoon {
                account.token = try await GoogleAPIClient.refreshAccessToken(refreshToken: originalRT)
            }
        } catch {
            logSink(.error, "Warm-up token refresh failed for \(account.email): \(error.localizedDescription)")
            return
        }

        let tokenStr = account.token.accessToken
        let projectId = account.quota?.projectId
        let result = await Task.detached(priority: .userInitiated) {
            await GoogleAPIClient.warmUpAccount(
                accessToken: tokenStr,
                projectId: projectId,
                targets: targets
            )
        }.value

        if result.succeeded {
            let modelsList = result.pingedModels.joined(separator: ", ")
            if result.errors.isEmpty {
                logSink(.success, "Warmed up \(account.email) via \(modelsList) — refreshing quota window…")
            } else {
                logSink(.warning, "Warmed up \(account.email) via \(modelsList) (partial: \(result.errors.joined(separator: "; ")))")
            }
            // Brief pause so Google updates the 5h window resetTime before we fetch fresh quota
            try? await Task.sleep(nanoseconds: 600_000_000)
            refreshingIds.insert(account.id)
            defer { refreshingIds.remove(account.id) }
            let outcome = await Self.fetchFreshAccountState(account, storedToken: originalToken)
            // Commit the token and quota together: an earlier token write would invalidate originalRT.
            do { try await mergeRefreshes([outcome], expectedTokens: [account.id: originalRT]) }
            catch { logSink(.error, "Warm-up save failed: \(error.localizedDescription)") }
        } else {
            await persistUpdatedToken(account, expectedRefreshToken: originalRT)
            let errText = result.errors.joined(separator: "; ")
            logSink(.error, "Warm-up failed for \(account.email): \(errText)")
        }
    }

    func warmUpAllAccounts() async {
        guard !isRefreshingAll, !isWarmingUpAll, warmingUpIds.isEmpty, !accounts.isEmpty else { return }
        let eligible = accounts.filter { acc in
            !isBusy(acc.id) && !acc.isDisabled && !(acc.quota?.needsVerification ?? false) && !(acc.quota?.isForbidden ?? false)
        }
        guard !eligible.isEmpty else {
            logSink(.warning, "Warm Up All: no eligible accounts (busy, disabled, forbidden, or require verification)")
            return
        }

        let originals = Dictionary(eligible.map { ($0.id, $0.token) }, uniquingKeysWith: { first, _ in first })
        let expectedTokens = originals.mapValues(\.refreshToken)
        isWarmingUpAll = true
        for acc in eligible {
            warmingUpIds.insert(acc.id)
        }
        defer {
            for acc in eligible {
                warmingUpIds.remove(acc.id)
                retryPendingImport(for: acc.id)
            }
            isWarmingUpAll = false
        }

        logSink(.step, "Warming up \(eligible.count) account(s) (minimal 'hi' ping)…")

        struct SingleOutcome: Sendable {
            let account: ManagedAccount
            let succeeded: Bool
            let pingedModels: [String]
            let errors: [String]
        }

        let outcomes: [SingleOutcome] = await withTaskGroup(of: SingleOutcome.self) { group in
            for acc in eligible {
                group.addTask {
                    var current = acc
                    do {
                        if current.token.isExpiredOrExpiringSoon {
                            let fresh = try await GoogleAPIClient.refreshAccessToken(refreshToken: current.token.refreshToken)
                            current.token = fresh
                        }
                    } catch {
                        return SingleOutcome(
                            account: current,
                            succeeded: false,
                            pingedModels: [],
                            errors: ["Token refresh failed: \(error.localizedDescription)"]
                        )
                    }
                    let targets = GoogleAPIClient.warmUpTargets(for: current, scope: .all)
                    let res = await GoogleAPIClient.warmUpAccount(
                        accessToken: current.token.accessToken,
                        projectId: current.quota?.projectId,
                        targets: targets
                    )
                    return SingleOutcome(
                        account: current,
                        succeeded: res.succeeded,
                        pingedModels: res.pingedModels,
                        errors: res.errors
                    )
                }
            }
            var list: [SingleOutcome] = []
            for await item in group {
                list.append(item)
            }
            return list
        }

        let okOutcomes = outcomes.filter(\.succeeded)
        for item in outcomes where !item.succeeded {
            let acc = item.account
            if let original = originals[acc.id], acc.token != original {
                await persistUpdatedToken(acc, expectedRefreshToken: original.refreshToken)
            }
            logSink(.warning, "Warm-up failed for \(item.account.email): \(item.errors.joined(separator: "; "))")
        }

        guard !okOutcomes.isEmpty else {
            logSink(.error, "Warm Up All failed for all \(eligible.count) account(s)")
            return
        }

        // Wait briefly so Google commits the new 5h resetTime before refreshing quotas
        try? await Task.sleep(nanoseconds: 800_000_000)

        for item in okOutcomes { refreshingIds.insert(item.account.id) }
        defer {
            for item in okOutcomes { refreshingIds.remove(item.account.id) }
        }

        let refreshedOutcomes: [RefreshOutcome] = await withTaskGroup(of: RefreshOutcome.self) { group in
            for item in okOutcomes {
                let acc = item.account
                group.addTask {
                    await Self.fetchFreshAccountState(acc, storedToken: originals[acc.id])
                }
            }
            var out: [RefreshOutcome] = []
            for await res in group {
                out.append(res)
            }
            return out
        }

        do { try await mergeRefreshes(refreshedOutcomes, expectedTokens: expectedTokens) }
        catch { logSink(.error, "Warm-up save failed: \(error.localizedDescription)"); return }
        if refreshedOutcomes.contains(where: { $0.transientError == nil && $0.account.lastError == nil }) {
            lastRefreshCompletedAt = Date()
        }
        logSink(.success, "Warmed up \(okOutcomes.count)/\(eligible.count) account(s) — 5h quota windows active")
    }

    func refreshAllQuotas(reason: String? = nil) async {
        guard !isRefreshingAll, !isWarmingUpAll, !accounts.isEmpty else { return }
        isRefreshingAll = true
        defer { isRefreshingAll = false }

        let snapshot = accounts.filter { !isBusy($0.id) }
        guard !snapshot.isEmpty else { return }
        for acc in snapshot {
            refreshingIds.insert(acc.id)
        }
        defer {
            for acc in snapshot {
                refreshingIds.remove(acc.id)
                retryPendingImport(for: acc.id)
            }
        }
        if let reason {
            logSink(.info, "Auto-refreshing quotas for \(snapshot.count) account(s) (\(reason))…")
        } else {
            logSink(.step, "Refreshing quotas for \(snapshot.count) account(s)…")
        }

        // Bound concurrency to 3 accounts at once to avoid bursting Google GFE right after wake/focus
        let maxConcurrent = 3
        let outcomes: [RefreshOutcome] = await withTaskGroup(of: RefreshOutcome.self) { group in
            var idx = 0
            let initialCount = min(maxConcurrent, snapshot.count)
            while idx < initialCount {
                let acc = snapshot[idx]
                idx += 1
                group.addTask { await Self.fetchFreshAccountState(acc) }
            }
            var out: [RefreshOutcome] = []
            out.reserveCapacity(snapshot.count)
            for await res in group {
                out.append(res)
                if idx < snapshot.count {
                    let acc = snapshot[idx]
                    idx += 1
                    group.addTask { await Self.fetchFreshAccountState(acc) }
                }
            }
            return out
        }

        let expectedTokens = Dictionary(snapshot.map { ($0.id, $0.token.refreshToken) }, uniquingKeysWith: { first, _ in first })
        do { try await mergeRefreshes(outcomes, expectedTokens: expectedTokens) }
        catch { logSink(.error, "Refresh save failed: \(error.localizedDescription)"); return }
        let okCount = outcomes.filter { $0.transientError == nil && $0.account.lastError == nil }.count
        if okCount > 0 {
            lastRefreshCompletedAt = Date()
        }
        refreshActiveCLIDetection()
        if okCount < outcomes.count {
            let firstErr = outcomes.compactMap { $0.transientError ?? $0.account.lastError }.first ?? "transient error"
            logSink(.warning, "Quota refresh partial: \(okCount)/\(outcomes.count) OK (\(firstErr))")
        } else {
            logSink(.success, "Quota refresh complete: \(okCount)/\(outcomes.count) OK")
        }
    }

    private struct RefreshOutcome: Sendable {
        let account: ManagedAccount
        let transientError: String?
        var rejectedAccessToken: String?
    }

    nonisolated static func isPermanentAuthError(_ error: Error) -> Bool {
        let desc = error.localizedDescription.lowercased()
        if case GoogleAPIError.unauthorized = error { return true }
        return desc.contains("invalid_grant") || desc.contains("invalid_client") || desc.contains("token has been expired or revoked")
    }

    nonisolated private static func fetchFreshAccountState(_ account: ManagedAccount, storedToken: OAuthTokenData? = nil) async -> RefreshOutcome {
        var acc = account
        var rejected: String?

        func attemptFetch() async throws -> AccountQuota {
            var token = acc.token
            if token.isExpiredOrExpiringSoon {
                token = try await GoogleAPIClient.refreshAccessToken(refreshToken: token.refreshToken)
                acc.token = token
            }
            do {
                return try await GoogleAPIClient.fetchQuota(accessToken: token.accessToken, preserving: acc.quota)
            } catch GoogleAPIError.unauthorized {
                // Retry once with a fresh token
                let fresh = try await GoogleAPIClient.refreshAccessToken(refreshToken: token.refreshToken)
                // A warm-up may already have rotated the credential in memory. CAS against
                // the originating disk token, never the intermediate token rejected upstream.
                rejected = (storedToken ?? account.token).accessToken
                acc.token = fresh
                return try await GoogleAPIClient.fetchQuota(accessToken: fresh.accessToken, preserving: acc.quota)
            }
        }

        var lastError: Error? = nil
        for attempt in 0..<2 {
            do {
                var quota = try await attemptFetch()
                if quota.subscriptionTier == nil {
                    quota.subscriptionTier = acc.quota?.subscriptionTier
                    quota.tierDisplayName = acc.quota?.tierDisplayName
                    quota.isTrial = acc.quota?.isTrial
                }
                acc.quota = quota
                acc.lastError = (quota.isForbidden && !quota.needsVerification)
                    ? (quota.forbiddenReason ?? "Forbidden (403)")
                    : nil
                acc.lastErrorAt = acc.lastError == nil ? nil : Int64(Date().timeIntervalSince1970)
                acc.authResultAt = Int64(Date().timeIntervalSince1970)
                return RefreshOutcome(account: acc, transientError: nil, rejectedAccessToken: rejected)
            } catch {
                lastError = error
                if attempt == 0 && !isPermanentAuthError(error) && !Task.isCancelled {
                    try? await Task.sleep(nanoseconds: 700_000_000)
                    continue
                }
                break
            }
        }

        let errMsg = lastError?.localizedDescription ?? "Quota refresh failed"
        // Preserve healthy cached quota on transient network/GFE/HTML-403 failures instead of wiping the card & pool
        let permanent = lastError.map(isPermanentAuthError) ?? false
        if !permanent, acc.quota != nil {
            if acc.lastError?.lowercased().contains("<html") == true || acc.lastError?.lowercased().contains("<!doctype") == true {
                acc.lastError = nil
                acc.lastErrorAt = nil
            }
            return RefreshOutcome(account: acc, transientError: errMsg, rejectedAccessToken: rejected)
        }
        acc.lastError = errMsg
        acc.lastErrorAt = permanent ? Int64(Date().timeIntervalSince1970) : nil
        return RefreshOutcome(account: acc, transientError: nil, rejectedAccessToken: rejected)
    }

    // MARK: - Switch Active CLI Account

    func switchToCLI(accountId: String) async {
        guard isSwitchingId == nil, var account = accounts.first(where: { $0.id == accountId }) else { return }
        isSwitchingId = accountId
        defer { isSwitchingId = nil }

        let original = account
        logSink(.step, "Switching agy CLI to \(account.email)…")
        do {
            let owner = try await Task.detached { try CLICredentialStore.globalSnapshot(timeout: 5) }.value
            if account.token.isExpiredOrExpiringSoon {
                let fresh = try await GoogleAPIClient.refreshAccessToken(refreshToken: account.token.refreshToken)
                account.token = fresh
            }
            account.lastUsed = Int64(Date().timeIntervalSince1970)
            let accToWrite = account
            try Task.checkCancellation()
            guard accounts.contains(where: { $0.id == original.id && $0.token == original.token }) else {
                throw Conflict.credentialChanged
            }
            let switched = try await transaction { store in
                // Persist rotation before touching the CLI. Keep the account lock through the
                // owner CAS so even another process cannot delete/reimport between check and switch.
                let commit = try store.updateTokenChecked(accountId: original.id, email: original.email,
                    token: accToWrite.token, lastUsed: accToWrite.lastUsed,
                    expectedRefreshToken: original.token.refreshToken, expectedAccessToken: original.token.accessToken)
                guard commit.committedTokenIDs.contains(original.id) else { throw Conflict.credentialChanged }
                let lock = try StoreLock(store.fileURL, timeout: 5)
                defer { withExtendedLifetime(lock) {} }
                let current = try JSONDecoder().decode(AccountsDatabase.self, from: Data(contentsOf: store.fileURL))
                guard let live = current.accounts.first(where: { $0.id == original.id }),
                      live.email == original.email, live.token == accToWrite.token else { throw Conflict.credentialChanged }
                let result = Result { try CLICredentialStore.switchActiveCLIAccount(live, expected: owner, timeout: 5) }
                return (current, result)
            }
            guard try switched.get() else { throw Conflict.credentialChanged }
            activeCLIDetectionGeneration += 1
            activeCLIRefreshToken = account.token.refreshToken
            logSink(.success, "Switched agy CLI active account to \(account.email) (Keychain + ~/.gemini synced)")
            Task { [weak self] in
                await self?.refreshActiveCLIAccountIfStale(minInterval: 45)
            }
        } catch {
            logSink(.error, "Switch failed: \(error.localizedDescription)")
        }
    }

    func smartRotateCLI() async {
        guard isSwitchingId == nil else { return }
        guard let target = AccountRotation.pickNextForRotation(
            accounts: accounts,
            currentRefreshToken: activeCLIRefreshToken
        ) else {
            logSink(.warning, "Smart Rotate: no healthy enabled account available")
            return
        }
        let tier = target.tierBadgeText ?? "—"
        let pct = target.effectiveQuotaPercentage()
        if isActiveInCLI(target) {
            logSink(.info, "Smart Rotate: already on best account \(target.email) [\(tier) · \(pct)%]")
            return
        }
        logSink(.step, "Smart Rotate picked \(target.email) [\(tier) · \(pct)%]")
        await switchToCLI(accountId: target.id)
    }

    func toggleAccountDisabled(id: String) async {
        guard let acc = accounts.first(where: { $0.id == id }) else { return }
        let nextDisabled = !acc.isDisabled
        do {
            try await transaction { (try $0.setDisabled(id: id, disabled: nextDisabled), ()) }
            if nextDisabled {
                logSink(.info, "Disabled \(acc.email) in Proxy pool, Smart Rotate & Warm Up All")
            } else {
                logSink(.success, "Re-enabled \(acc.email) in Proxy pool & Smart Rotate")
            }
        } catch {
            logSink(.error, "Failed to update \(acc.email): \(error.localizedDescription)")
        }
    }

    func useOnlyAccount(id: String) async {
        guard let acc = accounts.first(where: { $0.id == id }) else { return }
        do {
            let pausedCount = try await transaction { store in
                let db = try store.setExclusiveEnabled(id: id)
                return (db, db.accounts.filter(\.isDisabled).count)
            }
            logSink(.success, "Exclusive mode: only \(acc.email) is active (\(pausedCount) other account(s) paused)")
        } catch {
            logSink(.error, "Failed to set exclusive account: \(error.localizedDescription)")
        }
    }

    func enableAllAccounts() async {
        do {
            try await transaction { (try $0.enableAllAccounts(), ()) }
            logSink(.success, "Re-enabled all \(accounts.count) account(s) in Proxy pool & Smart Rotate")
        } catch {
            logSink(.error, "Failed to enable all accounts: \(error.localizedDescription)")
        }
    }

    // MARK: - Add / Import / Delete Accounts

    func startOAuthSignIn(openBrowser: Bool = true) async {
        guard !isSigningIn else { return }
        let sessionId = UUID()
        activeOAuthSessionId = sessionId
        isSigningIn = true
        pendingOAuthCopyOnly = !openBrowser
        defer {
            if activeOAuthSessionId == sessionId {
                activeOAuthServer?.stopInBackground()
                activeOAuthServer = nil
                activeOAuthSessionId = nil
                pendingOAuthURL = nil
                pendingOAuthCopyOnly = false
                isSigningIn = false
            }
        }

        // Resolve OAuth credentials off-MainActor before binding the loopback server
        let hasCreds = await Task.detached(priority: .userInitiated) {
            GoogleAPIClient.resolveClientCredentials() != nil
        }.value
        guard !Task.isCancelled, activeOAuthSessionId == sessionId else { return }
        guard hasCreds else {
            logSink(.error, "OAuth sign-in failed: Google OAuth credentials not found (install agy CLI or set OPENAG_OAUTH_CLIENT_ID / OPENAG_OAUTH_CLIENT_SECRET)")
            return
        }

        let server = OAuthLoopbackServer()
        activeOAuthServer = server
        do {
            try await server.startInBackground()
            guard !Task.isCancelled, activeOAuthSessionId == sessionId else {
                server.stopInBackground()
                return
            }
            guard let authURL = GoogleAPIClient.buildAuthURL(redirectURI: server.redirectURI, state: server.state) else {
                throw GoogleAPIError.invalidResponse("Google OAuth client credentials not found")
            }
            pendingOAuthURL = authURL.absoluteString

            if openBrowser {
                logSink(.step, "Opening Google OAuth in browser (callback port \(server.port))…")
                NSWorkspace.shared.open(authURL)
            } else {
                NSPasteboard.general.clearContents()
                guard NSPasteboard.general.setString(authURL.absoluteString, forType: .string) else {
                    logSink(.error, "Could not copy OAuth link")
                    return
                }
                logSink(.step, "Copied Google OAuth link to clipboard (listening on 127.0.0.1:\(server.port))…")
            }

            let code = try await server.waitForCode(timeoutSeconds: openBrowser ? 180 : 300)
            guard !Task.isCancelled, activeOAuthSessionId == sessionId else { return }
            logSink(.step, "Authorization code received, exchanging token…")
            let token = try await GoogleAPIClient.exchangeCode(code, redirectURI: server.redirectURI)
            guard !Task.isCancelled, activeOAuthSessionId == sessionId else { return }
            let info = try await GoogleAPIClient.fetchUserInfo(accessToken: token.accessToken)
            guard !Task.isCancelled, activeOAuthSessionId == sessionId else { return }
            var acc = ManagedAccount(email: info.email, name: info.name, token: token)
            let outcome = await Self.fetchFreshAccountState(acc)
            acc = outcome.account
            guard !Task.isCancelled, activeOAuthSessionId == sessionId else { return }
            try await upsertSignIn(outcome)
            logSink(.success, "Added account \(acc.email) [\(acc.tierBadgeText ?? "—")]")
        } catch OAuthLoopbackError.cancelled {
            // Already logged by cancelOAuthSignIn()
        } catch {
            guard !Task.isCancelled, activeOAuthSessionId == sessionId else { return }
            logSink(.error, "OAuth sign-in failed: \(error.localizedDescription)")
        }
    }

    func copyPendingOAuthURL() {
        guard let url = pendingOAuthURL else { return }
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(url, forType: .string) else { logSink(.error, "Copy failed"); return }
        logSink(.info, "Copied OAuth sign-in link to clipboard")
    }

    func cancelOAuthSignIn() {
        activeOAuthSessionId = nil
        activeOAuthServer?.stopInBackground()
        activeOAuthServer = nil
        pendingOAuthURL = nil
        pendingOAuthCopyOnly = false
        isSigningIn = false
        logSink(.info, "Cancelled browser sign-in")
    }

    func addByRefreshToken(_ rawToken: String) async {
        let rt = rawToken.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !rt.isEmpty else { return }
        logSink(.step, "Validating refresh token…")
        do {
            let token = try await GoogleAPIClient.refreshAccessToken(refreshToken: rt)
            let info = try await GoogleAPIClient.fetchUserInfo(accessToken: token.accessToken)
            var acc = ManagedAccount(email: info.email, name: info.name, token: token)
            let outcome = await Self.fetchFreshAccountState(acc)
            acc = outcome.account
            try await upsertSignIn(outcome)
            logSink(.success, "Added account \(acc.email) [\(acc.tierBadgeText ?? "—")]")
        } catch {
            logSink(.error, "Import refresh token failed: \(error.localizedDescription)")
        }
    }

    func importFromAntigravityTools() async {
        logSink(.step, "Importing accounts from ~/.antigravity_tools/accounts…")
        do {
            let res = try await transaction { store in
                let res = try store.importFromAntigravityTools()
                return (try store.loadChecked(), res)
            }
            refreshActiveCLIDetection()
            logSink(.success, "Antigravity Tools import: \(res.imported) added, \(res.updated) updated (total \(res.total))")
        } catch {
            logSink(.error, "Import failed: \(error.localizedDescription)")
        }
    }

    // MARK: - Batch Export & Import (agy accounts only)

    func exportAccountsToFile(_ url: URL) async {
        do {
            let count = try await Task.detached { [store] in try store.exportToFile(url) }.value
            logSink(.success, "Exported \(count) agy account(s) to \(url.lastPathComponent) (0600)")
        } catch {
            logSink(.error, "Export failed: \(error.localizedDescription)")
        }
    }

    func copyAccountsExportJSON() async {
        let snapshot = accounts
        do {
            let text = try await Task.detached {
                String(decoding: try AccountStore.exportAccountsJSON(snapshot), as: UTF8.self)
            }.value
            guard NSPasteboard.general.copyConcealed(text) else { logSink(.error, "Copy failed"); return }
            logSink(.success, "Copied \(snapshot.count) agy account(s) as JSON to clipboard")
        } catch {
            logSink(.error, "Copy export failed: \(error.localizedDescription)")
        }
    }

    func importAccountsBatch(from data: Data, sourceLabel: String) async {
        let entries = await Task.detached { AccountStore.parseImportEntries(from: data) }.value
        guard !entries.isEmpty else {
            logSink(.warning, "No agy accounts or refresh tokens found in \(sourceLabel)")
            return
        }
        logSink(.step, "Importing \(entries.count) account(s) from \(sourceLabel)…")

        let named = entries.filter { $0.email != nil }
        let unnamed = entries.filter { $0.email == nil }

        var addedCount = 0
        var updatedCount = 0
        var touchedEmails = Set<String>()

        if !named.isEmpty {
            do {
                let res = try await store.importValidatedNamedEntries(named)
                addedCount += res.imported
                updatedCount += res.updated
                for item in named {
                    if let e = item.email?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased(), !e.isEmpty {
                        touchedEmails.insert(e)
                    }
                }
                try await transaction { (try $0.loadChecked(), ()) }
            } catch AccountStore.ImportError.identityMismatch {
                logSink(.error, "Batch rejected: Google identity does not match the supplied email. Existing credentials preserved.")
                return
            } catch {
                logSink(.error, "Batch import validation or save failed: \(error.localizedDescription)")
                return
            }
        }

        // Resolve raw refresh tokens without email via Google userinfo
        for item in unnamed {
            do {
                let token = try await GoogleAPIClient.refreshAccessToken(refreshToken: item.refreshToken)
                let info = try await GoogleAPIClient.fetchUserInfo(accessToken: token.accessToken)
                let acc = ManagedAccount(email: info.email, name: info.name, token: token)
                let key = info.email.lowercased()
                guard !touchedEmails.contains(key) else { continue }
                let existed = accounts.contains { $0.email.lowercased() == key }
                try await transaction { (try $0.upsert(acc), ()) }
                touchedEmails.insert(info.email.lowercased())
                if existed { updatedCount += 1 } else { addedCount += 1 }
            } catch {
                logSink(.warning, "Skipped invalid token in batch: \(error.localizedDescription)")
            }
        }

        guard addedCount > 0 || updatedCount > 0 else {
            logSink(.warning, "Batch import from \(sourceLabel): no valid accounts imported")
            return
        }

        logSink(.success, "Batch import from \(sourceLabel): \(addedCount) added, \(updatedCount) updated — refreshing quotas…")
        let targets = accounts.filter { touchedEmails.contains($0.email.lowercased()) }
        if isRefreshingAll || isWarmingUpAll || targets.contains(where: { isBusy($0.id) }) {
            for acc in targets {
                await refreshAfterImport(for: acc.id)
            }
        } else {
            await refreshAllQuotas()
        }
    }

    func captureCurrentCLIAccount() async {
        logSink(.step, "Reading active agy CLI credentials from Keychain…")
        let snap = await Task.detached(priority: .userInitiated) {
            CLICredentialStore.readCurrentCLICredentials()
        }.value
        guard let snap else {
            logSink(.warning, "No active agy CLI credentials found in Keychain or ~/.gemini")
            return
        }
        await addByRefreshToken(snap.refreshToken)
        refreshActiveCLIDetection()
    }

    func deleteAccount(id: String) async {
        let email = accounts.first(where: { $0.id == id })?.email ?? id
        do {
            try await transaction { (try $0.delete(id: id), ()) }
            logSink(.info, "Removed account \(email)")
        } catch {
            logSink(.error, "Failed to remove \(email): \(error.localizedDescription)")
        }
    }

    func openVerificationURL(_ raw: String) {
        guard let safe = GoogleAPIClient.normalizeTrustedGoogleValidationURL(raw),
              let url = URL(string: safe) else {
            logSink(.warning, "Verification link is missing or not a trusted Google URL")
            return
        }
        NSWorkspace.shared.open(url)
        logSink(.info, "Opened Google account verification link in browser")
    }

    func copyVerificationURL(_ raw: String) {
        guard let safe = GoogleAPIClient.normalizeTrustedGoogleValidationURL(raw) else {
            logSink(.warning, "Verification link is missing or not a trusted Google URL")
            return
        }
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(safe, forType: .string) else { logSink(.error, "Copy failed"); return }
        logSink(.info, "Copied Google account verification link to clipboard")
    }

    /// Fetches a brand-new short-lived `plt=` verification URL live from Google before opening or copying.
    func handleFreshVerification(for accountId: String, openInBrowser: Bool) async {
        guard let account = accounts.first(where: { $0.id == accountId }) else { return }
        guard !isBusy(accountId) else { return }
        verifyingIds.insert(accountId)
        defer {
            verifyingIds.remove(accountId)
            retryPendingImport(for: accountId)
        }

        logSink(.step, "Fetching fresh verification link for \(account.email)…")
        refreshingIds.insert(accountId)
        defer { refreshingIds.remove(accountId) }
        let outcome = await Self.fetchFreshAccountState(account)
        let updated = outcome.account
        do { try await mergeRefreshes([outcome], expectedTokens: [account.id: account.token.refreshToken]) }
        catch { logSink(.error, "Verification save failed: \(error.localizedDescription)"); return }

        if outcome.transientError == nil, let freshURL = updated.quota?.validationURL {
            if openInBrowser {
                openVerificationURL(freshURL)
            } else {
                copyVerificationURL(freshURL)
            }
        } else if outcome.transientError == nil, updated.quota?.needsVerification == false && updated.lastError == nil {
            logSink(.success, "\(account.email) is already verified!")
        } else if let cached = account.quota?.validationURL {
            if let error = outcome.transientError {
                logSink(.warning, "Could not refresh verification link for \(account.email): \(error). Using cached link; it may have expired.")
            }
            if openInBrowser {
                openVerificationURL(cached)
            } else {
                copyVerificationURL(cached)
            }
        } else {
            logSink(.warning, "Could not obtain verification link for \(account.email)")
        }
    }
}
