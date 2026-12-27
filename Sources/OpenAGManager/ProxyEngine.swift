import Foundation
import AppKit
import OpenAGCore

struct ProxyBanner: Equatable {
    let id = UUID()
    let message: String
    let isError: Bool
}

@MainActor
final class ProxyEngine: ObservableObject {
    @Published var config: ProxyConfig
    @Published var isRunning: Bool = false
    @Published var activePort: Int = 8317
    @Published var totalRequests: Int = 0
    @Published var recentLogs: [ProxyRequestLog] = []
    @Published var isClaudeCodeLinked: Bool = false
    @Published var isOpenCodeLinked: Bool = false
    @Published var isPiLinked: Bool = false
    @Published var codexAuth: CodexAuthData? = nil
    @Published var codexAccounts: [CodexAccount] = []
    // Read once per TimelineView tick so idle sessions expire even without new logs.
    var codexActiveSessions: [String: Int] {
        isRunning && config.sessionLoadBalancing && config.codexEnabled ? server.activeCodexSessionCounts() : [:]
    }
    @Published var activeCodexAccountId: String? = nil
    @Published var isSigningInCodex: Bool = false
    @Published var codexSignInURL: URL? = nil
    @Published var isRefreshingCodexQuotas: Bool = false
    @Published var warmingUpCodexIds: Set<String> = []
    @Published var isWarmingUpAllCodex: Bool = false
    @Published var codexVaultCredentials: [CodexLoginCredential] = []
    @Published var codexModels: [CatalogModel] = []
    @Published var banner: ProxyBanner? = nil
    @Published var fetchingProviderIds: Set<String> = []

    var codexPickerModels: [CatalogModel] {
        ProxyConfig.mergedCodexModels(discovered: codexModels)
    }

    var onRequestLogged: ((ProxyRequestLog) -> Void)?

    private let store: ProxyConfigStore
    private let codexStore: CodexAuthStore
    private let codexVaultStore: CodexVaultStore
    private let server: LocalProxyServer
    private let autoLoadEnabled: Bool
    private let logSink: (LogLevel, String) -> Void
    private var latestAccounts: [ManagedAccount] = []
    private var lastCatalogModelIds: [String] = []
    private var codexOAuthServer: OAuthLoopbackServer?
    private var codexSignInTask: Task<Void, Never>?
    private var codexSyncTask: Task<Void, Never>?
    private var needsCodexSync = false
    private var lastCodexQuotaRefreshAt: Date? = nil
    private nonisolated(unsafe) var terminationObserver: NSObjectProtocol?

    init(
        store: ProxyConfigStore = ProxyConfigStore(),
        codexStore: CodexAuthStore = CodexAuthStore(),
        codexVaultStore: CodexVaultStore = CodexVaultStore(),
        initialAccounts: [ManagedAccount] = [],
        autoLoad: Bool = true,
        logSink: @escaping (LogLevel, String) -> Void,
        onAccountTokenRefreshed: @escaping @Sendable (ManagedAccount) -> Void
    ) {
        self.store = store
        self.codexStore = codexStore
        self.codexVaultStore = codexVaultStore
        self.autoLoadEnabled = autoLoad
        self.logSink = logSink
        self.latestAccounts = initialAccounts
        let loaded = autoLoad ? store.load() : ProxyConfig()
        let initialCodexModels = autoLoad ? codexStore.loadCachedModels() : []
        let initialCodexDB = autoLoad ? codexStore.loadDatabase() : CodexAccountsDatabase()
        self.config = loaded
        self.activePort = loaded.port
        self.codexAccounts = initialCodexDB.accounts
        self.activeCodexAccountId = initialCodexDB.activeAccountId
        self.codexAuth = initialCodexDB.accounts.first(where: { $0.id == initialCodexDB.activeAccountId })?.auth ?? initialCodexDB.accounts.first?.auth
        self.codexVaultCredentials = autoLoad ? codexVaultStore.loadAll() : []
        self.codexModels = initialCodexModels
        self.server = LocalProxyServer(config: loaded, codexModels: initialCodexModels, codexStore: codexStore)
        if !initialAccounts.isEmpty {
            self.server.updateAccounts(initialAccounts)
        }
        self.isClaudeCodeLinked = autoLoad ? ClientConfigHelper.isClaudeCodeConfiguredForProxy(port: loaded.port) : false
        self.isOpenCodeLinked = autoLoad ? ClientConfigHelper.isOpenCodeConfiguredForProxy(port: loaded.port) : false
        self.isPiLinked = autoLoad ? ClientConfigHelper.isPiConfiguredForProxy(port: loaded.port) : false
        self.lastCatalogModelIds = loaded.catalogModels(accounts: initialAccounts, codexModels: initialCodexModels).map(\.id)

        self.server.onAccountTokenRefreshed = onAccountTokenRefreshed
        self.server.onCodexAccountsChanged = { [weak self] in
            Task { @MainActor [weak self] in
                self?.scheduleCodexSync()
            }
        }
        self.server.onUnexpectedStop = { [weak self] reason in
            Task { @MainActor [weak self] in
                guard let self, !self.server.isRunning else { return }
                self.isRunning = false
                self.logSink(.error, "Local Proxy stopped unexpectedly: \(reason)")
                self.flashBanner("Proxy stopped unexpectedly: \(reason)", isError: true)
            }
        }
        self.server.onRequestLog = { [weak self] entry in
            Task { @MainActor [weak self] in
                guard let self else { return }
                self.totalRequests += 1
                self.recentLogs.insert(entry, at: 0)
                if self.recentLogs.count > 80 {
                    self.recentLogs.removeLast(self.recentLogs.count - 80)
                }
                self.onRequestLogged?(entry)
            }
        }

        if autoLoad {
            resyncLinkedClients(preserveExistingModel: true)
            if loaded.codexEnabled && !self.codexAccounts.isEmpty {
                Task { @MainActor [weak self] in
                    await self?.refreshCodexQuotas(quiet: true)
                    await self?.refreshCodexModels(quiet: true)
                }
            }
            terminationObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.shutdownForAppTermination() }
            }
        }
    }

    deinit {
        codexSyncTask?.cancel()
        codexSignInTask?.cancel()
        codexOAuthServer?.stop()
        if let observer = terminationObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func syncAccounts(_ accounts: [ManagedAccount]) {
        self.latestAccounts = accounts
        server.updateAccounts(accounts)
        let nextCatalogIds = config.catalogModels(accounts: accounts, codexModels: codexModels).map(\.id)
        let allModelsTemporarilyEmpty = !accounts.isEmpty && accounts.allSatisfy { ($0.quota?.models.isEmpty ?? true) }
        if nextCatalogIds != lastCatalogModelIds {
            if allModelsTemporarilyEmpty && nextCatalogIds.count < lastCatalogModelIds.count {
                // Avoid shrinking linked client catalogs during a transient quota outage
                return
            }
            lastCatalogModelIds = nextCatalogIds
            if autoLoadEnabled {
                refreshClientStatuses()
                resyncLinkedClients(preserveExistingModel: true)
            }
        }
    }

    var baseURL: String {
        "http://127.0.0.1:\(isRunning ? activePort : config.port)"
    }

    // MARK: - Server Lifecycle

    func toggleServer() {
        if isRunning {
            stopServer()
        } else {
            startServer()
        }
    }

    func startServer() {
        guard !isRunning else { return }
        server.updateConfig(config)
        do {
            try server.start(port: config.port)
            isRunning = true
            activePort = Int(server.activePort)
            if !config.autoStart {
                config.autoStart = true
                saveConfigOnly()
            }
            refreshClientStatuses()
            logSink(.success, "Local Proxy listening on http://127.0.0.1:\(activePort) (Anthropic /v1/messages + OpenAI /v1/chat/completions)")
        } catch {
            isRunning = false
            let msg = "Failed to start proxy: \(error.localizedDescription)"
            logSink(.error, msg)
            flashBanner(msg, isError: true)
        }
    }

    func stopServer() {
        if isRunning {
            server.stop()
            isRunning = false
            logSink(.info, "Local Proxy stopped")
        }
        if config.autoStart {
            config.autoStart = false
            saveConfigOnly()
        }
    }

    /// Stops the listener on app quit without clearing `config.autoStart` so the proxy auto-resumes on next launch.
    func shutdownForAppTermination() {
        cancelCodexSignIn()
        guard isRunning else { return }
        server.stop()
        isRunning = false
    }

    func updatePort(_ newPort: Int) {
        let clamped = max(1024, min(65535, newPort))
        guard clamped != config.port else { return }
        let oldPort = config.port
        let wasRunning = isRunning

        if autoLoadEnabled {
            refreshClientStatuses()
        }
        let prevClaudeLinked = isClaudeCodeLinked
        let prevOpenCodeLinked = isOpenCodeLinked
        let prevPiLinked = isPiLinked

        if wasRunning {
            server.stop()
            isRunning = false
            do {
                try server.start(port: clamped)
                isRunning = true
                activePort = Int(server.activePort)
            } catch {
                // Roll back to previous port and attempt to restore previous listener
                config.port = oldPort
                server.updateConfig(config)
                let msg = "Cannot bind port \(clamped): \(error.localizedDescription)"
                logSink(.error, msg)
                flashBanner(msg, isError: true)
                do {
                    try server.start(port: oldPort)
                    isRunning = true
                    activePort = Int(server.activePort)
                } catch {
                    let rollbackError = "Proxy stopped: failed to restore listener on port \(oldPort): \(error.localizedDescription)"
                    logSink(.error, rollbackError)
                    flashBanner(rollbackError, isError: true)
                }
                return
            }
        }

        config.port = clamped
        if !wasRunning {
            activePort = clamped
        }
        server.updateConfig(config)
        saveConfigOnly()

        if autoLoadEnabled {
            isClaudeCodeLinked = prevClaudeLinked
            isOpenCodeLinked = prevOpenCodeLinked
            isPiLinked = prevPiLinked
            resyncLinkedClients(preserveExistingModel: true)
            refreshClientStatuses()
        }
        if wasRunning {
            logSink(.success, "Local Proxy moved to http://127.0.0.1:\(activePort)")
        }
    }

    func updateDefaultAntigravityModel(_ model: String) {
        config.defaultAntigravityModel = model
        persistConfig(preserveExistingModel: false)
    }

    func updateDefaultCodexModel(_ model: String) {
        config.defaultCodexModel = model
        persistConfig(preserveExistingModel: false)
    }

    func setAntigravityEnabled(_ enabled: Bool) {
        config.antigravityEnabled = enabled
        if !enabled && config.defaultTargetId == ProxyConfig.antigravityTargetId {
            reassignDefaultTarget()
        }
        persistConfig()
        logSink(.info, "Antigravity Account Pool \(enabled ? "enabled" : "disabled")")
    }

    func setCodexEnabled(_ enabled: Bool) {
        config.codexEnabled = enabled
        if !enabled && config.defaultTargetId == ProxyConfig.codexTargetId {
            reassignDefaultTarget()
        }
        persistConfig()
        if enabled && !codexAccounts.isEmpty {
            Task { @MainActor [weak self] in
                await self?.refreshCodexQuotas(quiet: true)
                await self?.refreshCodexModels(quiet: true)
            }
        }
        logSink(.info, "Native Codex \(enabled ? "enabled" : "disabled")")
    }

    private func reassignDefaultTarget() {
        if config.codexEnabled {
            config.defaultTargetId = ProxyConfig.codexTargetId
        } else if config.antigravityEnabled {
            config.defaultTargetId = ProxyConfig.antigravityTargetId
        } else if let first = config.providers.first(where: \.enabled) {
            config.defaultTargetId = first.id
        }
    }

    // One background read per burst. If another write arrives during the read, queue a trailing refresh.
    func scheduleCodexSync() {
        needsCodexSync = true
        guard codexSyncTask == nil else { return }
        codexSyncTask = Task { [weak self, codexStore] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self else { return }
            self.needsCodexSync = false
            let db = await Task.detached(priority: .utility) { codexStore.loadDatabase() }.value
            guard !Task.isCancelled else { return }
            self.codexSyncTask = nil
            self.applyCodexDatabase(db)
            if self.needsCodexSync { self.scheduleCodexSync() }
        }
    }

    func syncCodexAccountsFromStore() {
        // Explicit UI mutations supersede any in-progress background snapshot.
        codexSyncTask?.cancel()
        codexSyncTask = nil
        needsCodexSync = false
        applyCodexDatabase(codexStore.loadDatabase())
    }

    private func applyCodexDatabase(_ db: CodexAccountsDatabase) {
        server.updateCodexEligibility(db.accounts)
        if codexAccounts != db.accounts { codexAccounts = db.accounts }
        if activeCodexAccountId != db.activeAccountId { activeCodexAccountId = db.activeAccountId }
        let auth = db.accounts.first(where: { $0.id == db.activeAccountId })?.auth ?? db.accounts.first?.auth
        if codexAuth != auth { codexAuth = auth }
    }

    func setSessionLoadBalancing(_ enabled: Bool) {
        guard config.sessionLoadBalancing != enabled else { return }
        config.sessionLoadBalancing = enabled
        server.updateConfig(config)
        saveConfigOnly()
        logSink(.info, enabled
            ? "Session load balancing enabled (parallel sessions spread across healthy accounts with per-session cache affinity)"
            : "Session load balancing disabled (sticky routing per pool/model group)")
        flashBanner(enabled ? "Codex & Antigravity: Balanced" : "Codex & Antigravity: Sticky")
    }

    func refreshCodexPool() {
        syncCodexAccountsFromStore()
        let cached = codexStore.loadCachedModels()
        if !cached.isEmpty && cached != codexModels {
            codexModels = cached
            server.updateCodexModels(cached)
            lastCatalogModelIds = config.catalogModels(accounts: latestAccounts, codexModels: cached).map(\.id)
            if autoLoadEnabled {
                refreshClientStatuses()
                resyncLinkedClients(preserveExistingModel: true)
            }
        }
        guard !codexAccounts.isEmpty else {
            reloadCodexAuth()
            return
        }
        Task { @MainActor [weak self] in
            await self?.refreshCodexQuotas(quiet: false)
            await self?.refreshCodexModels(quiet: false)
            if let self {
                let ready = self.codexAccounts.filter { $0.isHealthyForUse() }.count
                self.flashBanner("Refreshed Codex quotas (\(ready)/\(self.codexAccounts.count) ready)")
            }
        }
    }

    func reloadCodexAuth() {
        _ = codexStore.importFromExternalSources()
        syncCodexAccountsFromStore()
        let cached = codexStore.loadCachedModels()
        if !cached.isEmpty && cached != codexModels {
            codexModels = cached
            server.updateCodexModels(cached)
            lastCatalogModelIds = config.catalogModels(accounts: latestAccounts, codexModels: cached).map(\.id)
            if autoLoadEnabled {
                refreshClientStatuses()
                resyncLinkedClients(preserveExistingModel: true)
            }
        }
        if !codexAccounts.isEmpty {
            let count = codexAccounts.count
            flashBanner("Codex pool synced (\(count) account\(count == 1 ? "" : "s"))")
            logSink(.success, "Native Codex pool ready (\(count) ChatGPT account\(count == 1 ? "" : "s"))")
            Task { @MainActor [weak self] in
                await self?.refreshCodexQuotas(quiet: false)
                await self?.refreshCodexModels(quiet: false)
            }
        } else {
            flashBanner("No Codex accounts found — click Add Account or sign in via Codex", isError: true)
            logSink(.warning, "Codex auth not found in ~/.codex/auth.json or ~/.config/claude-code-proxy/codex/auth.json")
        }
    }

    func signInCodexAccount(openBrowser: Bool = true, isolatedProfileAccountId: String? = nil) {
        if isSigningInCodex { return }
        let oauthServer = OAuthLoopbackServer(
            port: CodexAuthStore.oauthCallbackPort,
            callbackPath: "/auth/callback",
            redirectHost: "localhost"
        )
        do {
            try oauthServer.start()
        } catch {
            let msg = "Could not bind localhost:\(CodexAuthStore.oauthCallbackPort) (\(error.localizedDescription))"
            flashBanner(msg, isError: true)
            logSink(.error, "ChatGPT OAuth: \(msg)")
            return
        }

        let pkce = CodexPKCESession(
            redirectURI: oauthServer.redirectURI,
            state: oauthServer.state,
            forceLoginPrompt: isolatedProfileAccountId == nil
        )
        codexOAuthServer = oauthServer
        codexSignInURL = pkce.authorizeURL
        isSigningInCodex = true
        logSink(.step, "Waiting for ChatGPT OAuth sign-in on localhost:\(oauthServer.port)…")
        if let profileId = isolatedProfileAccountId {
            let authURL = pkce.authorizeURL
            Task.detached(priority: .userInitiated) { [weak self] in
                do {
                    try CodexBrowserProfileManager.launchIsolatedBrowser(for: profileId, url: authURL)
                } catch {
                    await MainActor.run { [weak self] in
                        guard let self, self.codexOAuthServer === oauthServer else { return }
                        self.flashBanner(error.localizedDescription, isError: true)
                        self.logSink(.error, error.localizedDescription)
                        self.cancelCodexSignIn()
                    }
                }
            }
        } else if openBrowser {
            NSWorkspace.shared.open(pkce.authorizeURL)
        }

        codexSignInTask = Task { @MainActor [weak self, codexStore] in
            defer {
                oauthServer.stop()
                if let self, self.codexOAuthServer === oauthServer {
                    self.codexOAuthServer = nil
                    self.codexSignInURL = nil
                    self.isSigningInCodex = false
                    self.codexSignInTask = nil
                }
            }
            do {
                let code = try await oauthServer.waitForCode(timeoutSeconds: 240)
                guard !Task.isCancelled, self?.codexOAuthServer === oauthServer else { return }
                self?.logSink(.step, "Exchanging ChatGPT OAuth code…")
                let auth = try await CodexAuthStore.exchangeOAuthCode(
                    code: code,
                    codeVerifier: pkce.codeVerifier,
                    redirectURI: pkce.redirectURI
                )
                let saved: CodexAccount
                do {
                    guard !Task.isCancelled, let self, self.codexOAuthServer === oauthServer else { return }
                    if let profileId = isolatedProfileAccountId {
                        guard let expected = self.codexAccounts.first(where: { $0.id == profileId }),
                              expected.matchesIdentity(of: auth) else {
                            self.flashBanner("Signed-in account does not match the isolated profile", isError: true)
                            return
                        }
                    }
                    saved = try codexStore.upsertAccount(auth: auth, quota: nil, makeActive: self.codexAccounts.isEmpty)
                    self.syncCodexAccountsFromStore()
                }
                _ = try? await codexStore.fetchUsage(forAccountId: saved.id)
                guard !Task.isCancelled, let self, self.codexOAuthServer === oauthServer else { return }
                self.syncCodexAccountsFromStore()
                let updatedAccount = self.codexAccounts.first(where: { $0.id == saved.id }) ?? saved
                let label = updatedAccount.displayEmail
                self.flashBanner("Added ChatGPT account \(label)")
                self.logSink(.success, "Signed in ChatGPT Codex account \(label) (\(updatedAccount.normalizedPlan ?? "ChatGPT"))")
                await self.refreshCodexModels(quiet: true)
            } catch OAuthLoopbackError.cancelled {
                self?.logSink(.info, "ChatGPT OAuth sign-in cancelled")
            } catch {
                guard !Task.isCancelled, let self, self.codexOAuthServer === oauthServer else { return }
                self.flashBanner("ChatGPT sign-in failed: \(error.localizedDescription)", isError: true)
                self.logSink(.error, "ChatGPT OAuth failed: \(error.localizedDescription)")
            }
        }
    }

    func cancelCodexSignIn() {
        codexOAuthServer?.stop()
        codexSignInTask?.cancel()
        codexOAuthServer = nil
        codexSignInTask = nil
        codexSignInURL = nil
        isSigningInCodex = false
    }

    func copyCodexSignInURL() {
        guard let url = codexSignInURL else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(url.absoluteString, forType: .string)
        flashBanner("Copied ChatGPT login URL — paste in Incognito or another browser profile")
    }

    func refreshCodexQuotasIfStale(minInterval: TimeInterval = 60) async {
        guard autoLoadEnabled, !codexAccounts.isEmpty, !isRefreshingCodexQuotas else { return }
        if let last = lastCodexQuotaRefreshAt, Date().timeIntervalSince(last) < minInterval { return }
        await refreshCodexQuotas(quiet: true)
    }

    func refreshCodexQuotas(quiet: Bool = false) async {
        guard autoLoadEnabled, !codexAccounts.isEmpty, !isRefreshingCodexQuotas else { return }
        isRefreshingCodexQuotas = true
        defer { isRefreshingCodexQuotas = false }
        _ = await codexStore.refreshAllQuotas()
        lastCodexQuotaRefreshAt = Date()
        syncCodexAccountsFromStore()
        if !quiet {
            let readyCount = codexAccounts.filter { $0.isHealthyForUse() }.count
            logSink(.info, "Refreshed Codex quotas (\(readyCount)/\(codexAccounts.count) ready)")
        }
    }

    func refreshCodexQuota(for accountId: String) async {
        guard autoLoadEnabled else { return }
        do {
            _ = try await codexStore.fetchUsage(forAccountId: accountId)
            syncCodexAccountsFromStore()
        } catch {
            syncCodexAccountsFromStore()
            flashBanner("Codex quota refresh failed: \(error.localizedDescription)", isError: true)
        }
    }

    func setActiveCodexAccount(id: String) {
        do {
            try codexStore.setActiveAccount(id: id)
            syncCodexAccountsFromStore()
            if let acc = codexAccounts.first(where: { $0.id == id }) {
                flashBanner("Active ChatGPT account: \(acc.displayEmail)")
                logSink(.info, "Pinned active Codex account to \(acc.displayEmail)")
            }
        } catch {
            flashBanner("Could not switch Codex account: \(error.localizedDescription)", isError: true)
        }
    }

    func toggleCodexAccountDisabled(id: String) {
        guard let acc = codexAccounts.first(where: { $0.id == id }) else { return }
        let nextDisabled = !acc.disabled
        do {
            try codexStore.setAccountDisabled(id: id, disabled: nextDisabled)
            syncCodexAccountsFromStore()
            logSink(.info, "\(acc.displayEmail) \(nextDisabled ? "paused in" : "resumed in") Codex pool")
        } catch {
            flashBanner("Could not update Codex account: \(error.localizedDescription)", isError: true)
        }
    }

    func removeCodexAccount(id: String) {
        let email = codexAccounts.first(where: { $0.id == id })?.displayEmail ?? id
        do {
            try codexStore.removeAccount(id: id)
            syncCodexAccountsFromStore()
            flashBanner("Removed ChatGPT account \(email)")
            logSink(.info, "Removed ChatGPT Codex account \(email)")
        } catch {
            flashBanner("Could not remove Codex account: \(error.localizedDescription)", isError: true)
        }
    }

    // MARK: - Codex Warm-Up, Export / Import, Local Vault & Isolated Browser Profiles

    func warmUpCodexAccount(id: String) async {
        guard autoLoadEnabled, !warmingUpCodexIds.contains(id) else { return }
        warmingUpCodexIds.insert(id)
        defer { warmingUpCodexIds.remove(id) }

        let result = await codexStore.warmUpAccount(forAccountId: id)
        syncCodexAccountsFromStore()
        if result.success {
            flashBanner("Warmed up \(result.email) via \(result.model) (low)")
            logSink(.success, "Codex warm-up OK: \(result.email) via \(result.model) (low)")
        } else {
            let reason = result.error ?? "HTTP \(result.statusCode)"
            flashBanner("Warm-up failed for \(result.email): \(reason)", isError: true)
            logSink(.warning, "Codex warm-up failed for \(result.email) (\(result.model)): \(reason)")
        }
    }

    func warmUpAllCodexAccounts() async {
        guard autoLoadEnabled, !isWarmingUpAllCodex else { return }
        let nowSec = Int64(Date().timeIntervalSince1970)
        let targets = codexAccounts.filter { $0.isHealthyForUse(now: nowSec) && !warmingUpCodexIds.contains($0.id) }
        guard !targets.isEmpty else {
            flashBanner("No ready ChatGPT accounts to warm up", isError: true)
            return
        }

        isWarmingUpAllCodex = true
        for t in targets { warmingUpCodexIds.insert(t.id) }
        defer {
            for t in targets { warmingUpCodexIds.remove(t.id) }
            isWarmingUpAllCodex = false
        }

        logSink(.step, "Warming up \(targets.count) ChatGPT account(s) with lightweight Sol/Luna (low)…")
        let storeRef = codexStore
        let ids = targets.map(\.id)
        let results: [CodexAuthStore.WarmUpResult] = await withTaskGroup(of: CodexAuthStore.WarmUpResult.self) { group in
            for id in ids {
                group.addTask {
                    await storeRef.warmUpAccount(forAccountId: id)
                }
            }
            var out: [CodexAuthStore.WarmUpResult] = []
            for await item in group { out.append(item) }
            return out
        }
        syncCodexAccountsFromStore()
        let ok = results.filter(\.success).count
        let fail = results.count - ok
        if fail == 0 {
            flashBanner("Warmed up \(ok) ChatGPT account(s) — 5h timers active")
            logSink(.success, "Codex warm-up complete: \(ok)/\(results.count) OK")
        } else {
            flashBanner("Warmed up \(ok)/\(results.count) ChatGPT accounts (\(fail) failed)", isError: true)
            logSink(.warning, "Codex warm-up partial: \(ok)/\(results.count) OK, \(fail) failed")
        }
    }

    func copyCodexAccountExportJSON(id: String) {
        guard let acc = codexAccounts.first(where: { $0.id == id }) else { return }
        do {
            let data = try CodexAuthStore.exportSingleAccountJSON(acc)
            guard let text = String(data: data, encoding: .utf8) else { return }
            NSPasteboard.general.copyConcealed(text)
            flashBanner("Copied \(acc.displayEmail) JSON (paste into Open AGManager or ~/.codex/auth.json)")
            logSink(.info, "Copied portable Codex token JSON for \(acc.displayEmail)")
        } catch {
            flashBanner("Export failed: \(error.localizedDescription)", isError: true)
        }
    }

    func exportCodexAccountJSON(id: String, to url: URL) {
        guard let acc = codexAccounts.first(where: { $0.id == id }) else { return }
        do {
            let data = try CodexAuthStore.exportSingleAccountJSON(acc)
            try SystemOps.atomicReplace(path: url.path, data: data, mode: 0o600)
            flashBanner("Exported \(acc.displayEmail) to \(url.lastPathComponent) (0600)")
            logSink(.success, "Exported Codex account \(acc.displayEmail) to \(url.lastPathComponent)")
        } catch {
            flashBanner("Export failed: \(error.localizedDescription)", isError: true)
        }
    }

    func copyAllCodexAccountsExportJSON() {
        guard !codexAccounts.isEmpty else { return }
        do {
            let data = try codexStore.exportAllAccountsJSON()
            guard let text = String(data: data, encoding: .utf8) else { return }
            NSPasteboard.general.copyConcealed(text)
            flashBanner("Copied \(codexAccounts.count) ChatGPT account(s) JSON to clipboard")
            logSink(.info, "Copied portable Codex batch JSON (\(codexAccounts.count) account(s))")
        } catch {
            flashBanner("Export failed: \(error.localizedDescription)", isError: true)
        }
    }

    func exportAllCodexAccountsJSON(to url: URL) {
        guard !codexAccounts.isEmpty else { return }
        do {
            let data = try codexStore.exportAllAccountsJSON()
            try SystemOps.atomicReplace(path: url.path, data: data, mode: 0o600)
            flashBanner("Exported \(codexAccounts.count) ChatGPT account(s) to \(url.lastPathComponent) (0600)")
            logSink(.success, "Exported \(codexAccounts.count) Codex account(s) to \(url.lastPathComponent)")
        } catch {
            flashBanner("Export failed: \(error.localizedDescription)", isError: true)
        }
    }

    @discardableResult
    func importCodexAccountsFromJSONData(_ data: Data) -> Bool {
        do {
            let imported = try codexStore.importAccounts(from: data)
            syncCodexAccountsFromStore()
            flashBanner("Imported \(imported.count) ChatGPT account(s)")
            logSink(.success, "Imported \(imported.count) Codex account(s) into pool")
            let importedIds = imported.map(\.id)
            Task { @MainActor [weak self] in
                guard let self else { return }
                if self.isRefreshingCodexQuotas {
                    for id in importedIds {
                        _ = try? await self.codexStore.fetchUsage(forAccountId: id)
                    }
                    self.syncCodexAccountsFromStore()
                } else {
                    await self.refreshCodexQuotas(quiet: true)
                }
                await self.refreshCodexModels(quiet: true)
            }
            return true
        } catch {
            flashBanner("Import failed: \(error.localizedDescription)", isError: true)
            logSink(.error, "Codex import failed: \(error.localizedDescription)")
            return false
        }
    }

    func vaultCredential(for account: CodexAccount) -> CodexLoginCredential? {
        // displayEmail uses the trimmed auth email first, then the account label.
        let email = account.displayEmail
        return codexVaultCredentials.first(where: { $0.email.caseInsensitiveCompare(email) == .orderedSame })
    }

    func saveCodexVaultCredential(_ cred: CodexLoginCredential, replacing oldEmail: String? = nil) {
        defer { codexVaultCredentials = codexVaultStore.loadAll() }
        do {
            try codexVaultStore.upsert(cred)
            if let oldEmail, oldEmail.caseInsensitiveCompare(cred.email) != .orderedSame {
                try codexVaultStore.remove(email: oldEmail)
            }
            flashBanner("Saved local credentials & offline 2FA for \(cred.email)")
            logSink(.info, "Saved local Codex vault entry for \(cred.email) (0600)")
        } catch {
            flashBanner("Could not save vault entry: \(error.localizedDescription)", isError: true)
        }
    }

    func importCodexVaultLines(_ rawText: String) -> Int {
        let parsed = CodexVaultStore.parseVendorLines(rawText)
        guard !parsed.isEmpty else {
            flashBanner("No `email | password | 2fa` lines found", isError: true)
            return 0
        }
        do {
            let count = try codexVaultStore.upsertMany(parsed)
            codexVaultCredentials = codexVaultStore.loadAll()
            flashBanner("Saved \(count) account(s) to local 2FA vault (0600)")
            logSink(.success, "Imported \(count) credential(s) into local Codex vault")
            return count
        } catch {
            flashBanner("Could not save vault entries: \(error.localizedDescription)", isError: true)
            return 0
        }
    }

    func deleteCodexVaultCredential(email: String) {
        do {
            try codexVaultStore.remove(email: email)
            codexVaultCredentials = codexVaultStore.loadAll()
            flashBanner("Removed local credentials for \(email)")
        } catch {
            flashBanner("Could not remove vault entry: \(error.localizedDescription)", isError: true)
        }
    }

    func hasSavedBrowserProfile(for account: CodexAccount) -> Bool {
        CodexBrowserProfileManager.hasSavedSession(for: account.id)
    }

    func openCodexBrowserProfile(for accountId: String) {
        guard let acc = codexAccounts.first(where: { $0.id == accountId }) else { return }
        let email = acc.displayEmail
        let accId = acc.id
        Task.detached(priority: .userInitiated) { [weak self] in
            do {
                try CodexBrowserProfileManager.launchIsolatedBrowser(
                    for: accId,
                    url: URL(string: "https://chatgpt.com")!
                )
                await MainActor.run { [weak self] in
                    self?.flashBanner("Opened isolated Chrome profile for \(email)")
                    self?.logSink(.info, "Launched isolated browser profile for \(email)")
                }
            } catch {
                await MainActor.run { [weak self] in
                    self?.flashBanner(error.localizedDescription, isError: true)
                    self?.logSink(.error, error.localizedDescription)
                }
            }
        }
    }

    func refreshCodexModels(quiet: Bool = true) async {
        guard autoLoadEnabled, !codexAccounts.isEmpty, (config.codexEnabled || !quiet) else { return }
        do {
            let fetched = try await codexStore.fetchAvailableModels()
            syncCodexAccountsFromStore()
            guard !fetched.isEmpty else { return }
            let hasPaidAccount = codexAccounts.contains { !$0.disabled && $0.tierScore >= 1000 }
            if hasPaidAccount && !codexModels.isEmpty && fetched.count < codexModels.count
                && !fetched.contains(where: { $0.id.lowercased().contains("astra") })
                && codexModels.contains(where: { $0.id.lowercased().contains("astra") }) {
                return
            }
            let changed = fetched != codexModels
            if changed {
                self.codexModels = fetched
                server.updateCodexModels(fetched)
                lastCatalogModelIds = config.catalogModels(accounts: latestAccounts, codexModels: fetched).map(\.id)
                refreshClientStatuses()
                resyncLinkedClients(preserveExistingModel: true)
                logSink(.success, "Synced \(fetched.count) Codex model(s) from ChatGPT")
                if !quiet {
                    flashBanner("Codex catalog synced (\(fetched.count) models)")
                }
            }
        } catch {
            if !quiet {
                logSink(.warning, "Could not refresh Codex model catalog: \(error.localizedDescription)")
            }
        }
    }

    func updateDefaultTarget(_ targetId: String) {
        config.defaultTargetId = targetId
        persistConfig(preserveExistingModel: false)
    }

    func updateAPIKey(_ key: String, requireAuth: Bool) {
        config.apiKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        config.requireAuth = requireAuth
        persistConfig()
    }

    // MARK: - Providers & Routing Rules

    func addProvider(_ provider: CustomAPIProvider) {
        config.providers.append(provider)
        persistConfig()
        logSink(.success, "Added custom provider '\(provider.name)' (\(provider.protocolKind.displayName))")
    }

    func updateProvider(_ updated: CustomAPIProvider) {
        guard let idx = config.providers.firstIndex(where: { $0.id == updated.id }) else { return }
        config.providers[idx] = updated
        persistConfig()
        flashBanner("Updated '\(updated.name)' (\(updated.allConfiguredModels.count) model(s))")
        logSink(.success, "Updated custom provider '\(updated.name)' (models: \(updated.allConfiguredModels.joined(separator: ", ")))")
    }

    func fetchModels(forProviderId id: String) async {
        guard let provider = config.providers.first(where: { $0.id == id }) else { return }
        guard !fetchingProviderIds.contains(id) else { return }
        fetchingProviderIds.insert(id)
        defer { fetchingProviderIds.remove(id) }

        do {
            let discovered = try await provider.fetchAvailableModels()
            guard let idx = config.providers.firstIndex(where: { $0.id == id }),
                  config.providers[idx].baseURL == provider.baseURL,
                  config.providers[idx].protocolKind == provider.protocolKind,
                  config.providers[idx].apiKey == provider.apiKey else { return }
            guard !discovered.isEmpty else {
                flashBanner("No models returned from \(provider.name) (/v1/models)", isError: true)
                logSink(.warning, "GET /v1/models returned empty list for \(provider.name) — keeping existing models")
                return
            }
            config.providers[idx].models = discovered
            if config.providers[idx].defaultModel.isEmpty, let first = discovered.first {
                config.providers[idx].defaultModel = first
            }
            persistConfig()
            flashBanner("Loaded \(discovered.count) model(s) from \(provider.name)")
            logSink(.success, "Fetched \(discovered.count) model(s) from \(provider.name) (/v1/models)")
        } catch {
            flashBanner("Failed to fetch models from \(provider.name)", isError: true)
            logSink(.warning, "Fetch /v1/models failed for \(provider.name): \(error.localizedDescription)")
        }
    }

    func toggleProvider(id: String) {
        guard let idx = config.providers.firstIndex(where: { $0.id == id }) else { return }
        config.providers[idx].enabled.toggle()
        if !config.providers[idx].enabled && config.defaultTargetId == id {
            reassignDefaultTarget()
        }
        persistConfig()
    }

    func deleteProvider(id: String) {
        let name = config.providers.first(where: { $0.id == id })?.name ?? id
        config.providers.removeAll { $0.id == id }
        config.modelRoutes.removeAll { $0.targetId == id }
        if config.defaultTargetId == id {
            reassignDefaultTarget()
        }
        persistConfig()
        logSink(.info, "Removed custom provider '\(name)'")
    }

    func addRoute(_ rule: ModelRouteRule) {
        config.modelRoutes.append(rule)
        persistConfig()
        logSink(.info, "Added model route '\(rule.pattern)' → \(targetDisplayName(rule.targetId))")
    }

    func deleteRoute(id: String) {
        config.modelRoutes.removeAll { $0.id == id }
        persistConfig()
    }

    func targetDisplayName(_ targetId: String) -> String {
        if targetId == ProxyConfig.antigravityTargetId {
            return "Antigravity Pool"
        }
        if targetId == ProxyConfig.codexTargetId {
            return "Native Codex"
        }
        return config.providers.first(where: { $0.id == targetId })?.name ?? targetId
    }

    func clearLogs() {
        recentLogs.removeAll()
    }

    // MARK: - Client Config Integration (Claude Code / OpenCode / Pi)

    func refreshClientStatuses() {
        guard autoLoadEnabled else { return }
        let port = isRunning ? activePort : config.port
        isClaudeCodeLinked = ClientConfigHelper.isClaudeCodeConfiguredForProxy(port: port)
        isOpenCodeLinked = ClientConfigHelper.isOpenCodeConfiguredForProxy(port: port)
        isPiLinked = ClientConfigHelper.isPiConfiguredForProxy(port: port)
    }

    func applyToClaudeCode() {
        let model = config.activeDefaultModel
        let models = config.catalogModels(accounts: latestAccounts, codexModels: codexModels)
        do {
            try ClientConfigHelper.applyToClaudeCode(
                baseURL: baseURL,
                apiKey: config.apiKey,
                model: model,
                models: models
            )
            refreshClientStatuses()
            flashBanner("Applied to Claude Code (~/.claude/settings.json · \(models.count) models in /model)")
            logSink(.success, "Configured Claude Code → \(baseURL) (default: \(model), \(models.count) models in /model picker)")
        } catch {
            let msg = "Failed to configure Claude Code: \(error.localizedDescription)"
            flashBanner(msg, isError: true)
            logSink(.error, msg)
        }
    }

    func resetClaudeCodeToPro() {
        do {
            try ClientConfigHelper.resetClaudeCodeToPro()
            refreshClientStatuses()
            flashBanner("Reset Claude Code to default Pro subscription")
            logSink(.info, "Cleared proxy overrides from ~/.claude/settings.json")
        } catch {
            let msg = "Failed to reset Claude Code: \(error.localizedDescription)"
            flashBanner(msg, isError: true)
            logSink(.error, msg)
        }
    }

    func applyToOpenCode() {
        let model = config.activeDefaultModel
        let models = config.catalogModels(accounts: latestAccounts, codexModels: codexModels)
        do {
            try ClientConfigHelper.applyToOpenCode(
                baseURL: baseURL,
                apiKey: config.apiKey,
                defaultModel: model,
                models: models
            )
            refreshClientStatuses()
            flashBanner("Applied to OpenCode (~/.config/opencode/opencode.json · openag/\(model))")
            logSink(.success, "Configured OpenCode → \(baseURL)/v1 (default: openag/\(model), \(models.count) models)")
        } catch {
            let msg = "Failed to configure OpenCode: \(error.localizedDescription)"
            flashBanner(msg, isError: true)
            logSink(.error, msg)
        }
    }

    func resetOpenCode() {
        do {
            try ClientConfigHelper.resetOpenCode()
            refreshClientStatuses()
            flashBanner("Removed Open AGManager Proxy provider from OpenCode")
            logSink(.info, "Removed openag provider from ~/.config/opencode/opencode.json")
        } catch {
            let msg = "Failed to reset OpenCode: \(error.localizedDescription)"
            flashBanner(msg, isError: true)
            logSink(.error, msg)
        }
    }

    func applyToPi() {
        let model = config.activeDefaultModel
        let models = config.catalogModels(accounts: latestAccounts, codexModels: codexModels)
        do {
            try ClientConfigHelper.applyToPi(
                baseURL: baseURL,
                apiKey: config.apiKey,
                defaultModel: model,
                models: models
            )
            refreshClientStatuses()
            flashBanner("Applied to Pi (~/.pi/agent/models.json + settings.json · \(model))")
            logSink(.success, "Configured Pi → \(baseURL) (default: openag/\(model), \(models.count) models)")
        } catch {
            let msg = "Failed to configure Pi: \(error.localizedDescription)"
            flashBanner(msg, isError: true)
            logSink(.error, msg)
        }
    }

    func resetPi() {
        do {
            try ClientConfigHelper.resetPi()
            refreshClientStatuses()
            flashBanner("Removed Open AGManager Proxy provider from Pi")
            logSink(.info, "Removed openag provider from ~/.pi/agent/models.json & settings.json")
        } catch {
            let msg = "Failed to reset Pi: \(error.localizedDescription)"
            flashBanner(msg, isError: true)
            logSink(.error, msg)
        }
    }

    func copyBaseURL() {
        copyToPasteboard("\(baseURL)/v1")
        flashBanner("Copied \(baseURL)/v1")
    }

    private func copyToPasteboard(_ text: String) {
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
    }

    private func flashBanner(_ text: String, isError: Bool = false) {
        let next = ProxyBanner(message: text, isError: isError)
        banner = next
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: isError ? 6_000_000_000 : 4_000_000_000)
            await MainActor.run {
                if self?.banner?.id == next.id {
                    self?.banner = nil
                }
            }
        }
    }

    private func saveConfigOnly() {
        server.updateConfig(config)
        do {
            try store.save(config)
        } catch {
            logSink(.error, "Failed to save proxy_config.json: \(error.localizedDescription)")
        }
    }

    private func persistConfig(preserveExistingModel: Bool = true) {
        saveConfigOnly()
        lastCatalogModelIds = config.catalogModels(accounts: latestAccounts, codexModels: codexModels).map(\.id)
        if autoLoadEnabled {
            refreshClientStatuses()
            resyncLinkedClients(preserveExistingModel: preserveExistingModel)
        }
    }

    private func resyncLinkedClients(preserveExistingModel: Bool = false) {
        let model = config.activeDefaultModel
        let models = config.catalogModels(accounts: latestAccounts, codexModels: codexModels)
        if isClaudeCodeLinked {
            do {
                try ClientConfigHelper.applyToClaudeCode(baseURL: baseURL, apiKey: config.apiKey, model: model, models: models, preserveExistingModel: preserveExistingModel)
            } catch {
                logSink(.warning, "Could not sync Claude Code config: \(error.localizedDescription)")
            }
        }
        if isOpenCodeLinked {
            do {
                try ClientConfigHelper.applyToOpenCode(baseURL: baseURL, apiKey: config.apiKey, defaultModel: model, models: models, preserveExistingModel: preserveExistingModel)
            } catch {
                logSink(.warning, "Could not sync OpenCode config: \(error.localizedDescription)")
            }
        }
        if isPiLinked {
            do {
                try ClientConfigHelper.applyToPi(baseURL: baseURL, apiKey: config.apiKey, defaultModel: model, models: models, preserveExistingModel: preserveExistingModel)
            } catch {
                logSink(.warning, "Could not sync Pi config: \(error.localizedDescription)")
            }
        }
    }
}
