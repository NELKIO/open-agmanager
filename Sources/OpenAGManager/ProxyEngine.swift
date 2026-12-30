import Foundation
import AppKit
import OpenAGCore

struct ProxyBanner: Equatable {
    let id = UUID()
    let message: String
    let isError: Bool
}

// stopAsync cancels connections, but a winding-down request can still emit its last log.
// Such a request owns the server, which owns the log closure and thus this group entry.
private final class RequestLifetime: Sendable {
    let deliveries: DispatchGroup
    init(_ deliveries: DispatchGroup) {
        self.deliveries = deliveries
        deliveries.enter()
    }
    deinit { deliveries.leave() }
}

@MainActor
final class ProxyEngine: ObservableObject {
    @Published var config = ProxyConfig()
    @Published private(set) var configError: String?
    @Published private(set) var changingConfig = false
    @Published var isRunning = false
    @Published var activePort = 8317
    @Published var totalRequests = 0
    @Published var recentLogs: [ProxyRequestLog] = []
    @Published var isClaudeCodeLinked = false
    @Published var isOpenCodeLinked = false
    @Published var isPiLinked = false
    @Published var codexAuth: CodexAuthData?
    @Published var codexAccounts: [CodexAccount] = []
    @Published var activeCodexAccountId: String?
    @Published var isSigningInCodex = false
    @Published var codexSignInURL: URL?
    @Published var isRefreshingCodexQuotas = false
    @Published var warmingUpCodexIds: Set<String> = []
    @Published var isWarmingUpAllCodex = false
    @Published private var vaultEntries: [CodexLoginCredential] = []
    @Published private var browserProfiles: Set<String> = []
    private var profileRevision = UUID()
    @Published var codexModels: [CatalogModel] = []
    @Published var banner: ProxyBanner?
    @Published var fetchingProviderIds: Set<String> = []

    var canEditConfig: Bool { !changingConfig && configError == nil && !terminating }
    var baseURL: String { "http://127.0.0.1:\(isRunning ? activePort : config.port)" }
    var codexActiveSessions: [String: Int] {
        isRunning && config.sessionLoadBalancing && config.codexEnabled ? server?.activeCodexSessionCounts() ?? [:] : [:]
    }
    var codexPickerModels: [CatalogModel] { ProxyConfig.mergedCodexModels(discovered: codexModels) }
    var onRequestLogged: ((ProxyRequestLog) -> Void)?

    private let store: ProxyConfigStore
    private let codexStore: CodexAuthStore
    private let codexVaultStore: CodexVaultStore
    private var server: LocalProxyServer?
    private let autoLoadEnabled: Bool
    private let logSink: (LogLevel, String) -> Void
    private let deliveries = DispatchGroup()
    private var terminating = false
    private var lifecycle = UUID()
    private var latestAccounts: [ManagedAccount]
    private var lastCatalogModelIds: [String] = []
    private var codexOAuthServer: OAuthLoopbackServer?
    private var codexSignInTask: Task<Void, Never>?
    private var codexSyncTask: Task<Void, Never>?
    private var needsCodexSync = false
    private var codexReadRevision = UUID()
    private var poolGeneration = UUID()
    private var discovering = false
    private var trailingDiscovery: Bool?
    private var lastCodexQuotaRefreshAt: Date?
    private let clientQueue = DispatchQueue(label: "OpenAGManager.clients", qos: .utility)
    private var clientRevision = UUID()
    private var lastSyncedDefault: String?
    private var vaultRevision = UUID()

    init(
        store: ProxyConfigStore = ProxyConfigStore(),
        codexStore: CodexAuthStore = CodexAuthStore(),
        codexVaultStore: CodexVaultStore = CodexVaultStore(),
        initialAccounts: [ManagedAccount] = [],
        autoLoad: Bool = true,
        logSink: @escaping (LogLevel, String) -> Void,
        onAccountTokenRefreshed: (@Sendable (ManagedAccount) -> Void)? = nil,
        onAccountTokenRefreshedWithExpected: (@MainActor @Sendable (ManagedAccount, String, String?) async -> Void)? = nil
    ) {
        self.store = store
        self.codexStore = codexStore
        self.codexVaultStore = codexVaultStore
        self.autoLoadEnabled = autoLoad
        self.logSink = logSink
        self.latestAccounts = initialAccounts
        let server = LocalProxyServer(accounts: initialAccounts, codexStore: codexStore)
        self.server = server
        server.onAccountTokenRefreshedWithExpected = { [deliveries] account, original, rejected in
            deliveries.enter()
            Task { @MainActor in
                defer { deliveries.leave() }
                if let onAccountTokenRefreshedWithExpected {
                    await onAccountTokenRefreshedWithExpected(account, original, rejected)
                } else { onAccountTokenRefreshed?(account) }
            }
        }
        server.onCodexAccountsChanged = { [weak self] in
            Task { @MainActor in self?.scheduleCodexSync() }
        }
        server.onUnexpectedStop = { [weak self] reason in
            Task { @MainActor in
                guard let self, !self.terminating, let server = self.server, !server.isRunning else { return }
                // Core tears down the failed listener's connections before this callback.
                self.isRunning = false
                self.activePort = self.config.port
                self.reportError("Proxy stopped unexpectedly: \(reason)")
                if !self.changingConfig { await server.stopAsync() }
            }
        }
        server.onRequestLog = { [weak self, lifetime = RequestLifetime(deliveries)] entry in
            let deliveries = lifetime.deliveries
            deliveries.enter()
            Task { @MainActor in
                defer { deliveries.leave() }
                guard let self else { return }
                self.totalRequests += 1
                self.recentLogs.insert(entry, at: 0)
                if self.recentLogs.count > 80 { self.recentLogs.removeLast() }
                self.onRequestLogged?(entry)
            }
        }
        if autoLoad { loadConfiguration() }
    }

    deinit {
        codexSyncTask?.cancel()
        codexSignInTask?.cancel()
        codexOAuthServer?.stopInBackground()
    }

    // MARK: - Configuration and listener transactions

    func loadConfiguration() {
        guard !changingConfig, !terminating, !isRunning else { return }
        changingConfig = true
        let generation = lifecycle
        Task { [store, codexStore, codexVaultStore] in
            do {
                let (loaded, db, models, vault) = try await Task.detached {
                    (try store.loadChecked(), codexStore.loadDatabase(), codexStore.loadCachedModels(), codexVaultStore.loadAll())
                }.value
                guard generation == lifecycle else { return }
                configError = nil
                config = loaded
                activePort = loaded.port
                server?.updateConfig(loaded)
                applyCodexDatabase(db)
                vaultEntries = vault
                codexModels = models
                server?.updateCodexModels(models)
                changingConfig = false
                syncCatalog()
                if loaded.autoStart { startServer() }
                if loaded.codexEnabled { refreshPoolQuietly() }
            } catch {
                guard generation == lifecycle else { return }
                changingConfig = false
                let message = "Cannot load proxy_config.json: \(error.localizedDescription) Repair the file and retry. Startup and saving are blocked."
                configError = message
                logSink(.error, message)
            }
        }
    }

    func syncAccounts(_ accounts: [ManagedAccount]) {
        latestAccounts = accounts
        server?.updateAccounts(accounts)
        let ids = catalog.map(\.id)
        guard ids != lastCatalogModelIds, canEditConfig else { return }
        if ids.count < lastCatalogModelIds.count, !accounts.isEmpty,
           accounts.allSatisfy({ $0.quota?.models.isEmpty ?? true }) { return }
        syncCatalog()
    }

    private var catalog: [CatalogModel] { config.catalogModels(accounts: latestAccounts, codexModels: codexModels) }

    private func persistConfig(_ proposed: ProxyConfig) async throws {
        guard configError == nil, !terminating else { throw CancellationError() }
        try proposed.validate()
        try await Task.detached { [store] in try store.save(proposed) }.value
    }

    /// Only a persisted, validated candidate can reach the listener or linked clients.
    /// A bind failure restores the old file before attempting the old port.
    private func commit(_ candidate: ProxyConfig, running: Bool? = nil, setDefault: Bool = false,
                        success: String? = nil, afterCommit: (() -> Void)? = nil) {
        guard canEditConfig, let server else { return }
        let previous = config
        let generation = UUID()
        lifecycle = generation
        changingConfig = true
        Task {
            defer { if generation == lifecycle { changingConfig = false } }
            let moved = candidate.port != previous.port
            let wasRunning = server.isRunning
            do {
                try candidate.validate()
                if candidate != previous { try await persistConfig(candidate) }
                guard generation == lifecycle else { return }
                if running == false || (moved && wasRunning) {
                    await server.stopAsync()
                    guard generation == lifecycle else { return }
                    isRunning = false
                }
                server.updateConfig(candidate)
                if running == true || (moved && wasRunning && running == nil) {
                    do {
                        try await server.startAsync(port: candidate.port)
                    } catch {
                        guard generation == lifecycle else { return }
                        await server.stopAsync()
                        guard generation == lifecycle else { return }
                        isRunning = false
                        do {
                            if candidate != previous { try await persistConfig(previous) }
                        } catch {
                            config = candidate
                            activePort = candidate.port
                            configError = "Bind failed and proxy_config.json rollback failed: \(error.localizedDescription). Repair and retry."
                            reportError(configError!)
                            return
                        }
                        guard generation == lifecycle else { return }
                        server.updateConfig(previous)
                        if wasRunning {
                            do { try await server.startAsync(port: previous.port) }
                            catch { reportError("Could not restore listener on \(previous.port): \(error.localizedDescription)"); return }
                        }
                        guard generation == lifecycle else { return }
                        isRunning = server.isRunning
                        reportError("Cannot bind port \(candidate.port): \(error.localizedDescription)")
                        return
                    }
                }
                guard generation == lifecycle else { return }
                config = candidate
                isRunning = server.isRunning
                activePort = isRunning ? Int(server.activePort) : candidate.port
                if candidate.codexEnabled != previous.codexEnabled { poolGeneration = UUID() }
                syncCatalog(previousPort: previous.port, setDefault: setDefault)
                if let success, running != true || isRunning {
                    logSink(.success, success)
                    if running == nil { flashBanner(success) }
                }
                afterCommit?()
            } catch {
                guard generation == lifecycle else { return }
                reportError("Could not save proxy_config.json: \(error.localizedDescription)")
            }
        }
    }

    func toggleServer() { isRunning ? stopServer() : startServer() }

    func startServer(port: Int? = nil) {
        guard !isRunning else { return }
        var next = config
        if let port { next.port = max(1024, min(65535, port)) }
        next.autoStart = true
        commit(next, running: true, success: "Local Proxy listening on http://127.0.0.1:\(next.port)")
    }

    func stopServer() {
        var next = config
        next.autoStart = false
        commit(next, running: false, success: "Local Proxy stopped")
    }

    func shutdownForAppTermination() async {
        terminating = true
        lifecycle = UUID()
        cancelCodexSignIn()
        codexSyncTask?.cancel()
        await server?.stopAsync()
        server = nil
        isRunning = false
        // Wait for the final request owner AND all posted MainActor deliveries.
        await withCheckedContinuation { reply in deliveries.notify(queue: .main) { reply.resume() } }
    }

    func updatePort(_ newPort: Int) {
        var next = config
        next.port = max(1024, min(65535, newPort))
        guard next != config else { return }
        commit(next, success: "Proxy port updated to \(next.port)")
    }

    func updateDefaultAntigravityModel(_ model: String) {
        var next = config
        next.defaultAntigravityModel = model
        commit(next)
    }

    func updateDefaultCodexModel(_ model: String) {
        var next = config
        next.defaultCodexModel = model
        commit(next)
    }

    func setAntigravityEnabled(_ enabled: Bool) {
        var next = config
        next.antigravityEnabled = enabled
        if !enabled { reassignDefault(&next, disabling: ProxyConfig.antigravityTargetId) }
        commit(next)
    }

    func setCodexEnabled(_ enabled: Bool) {
        var next = config
        next.codexEnabled = enabled
        if !enabled { reassignDefault(&next, disabling: ProxyConfig.codexTargetId) }
        commit(next) { [weak self] in if enabled { self?.refreshPoolQuietly() } }
    }

    private func reassignDefault(_ next: inout ProxyConfig, disabling id: String) {
        guard next.defaultTargetId == id else { return }
        if next.codexEnabled { next.defaultTargetId = ProxyConfig.codexTargetId }
        else if next.antigravityEnabled { next.defaultTargetId = ProxyConfig.antigravityTargetId }
        else if let first = next.providers.first(where: \.enabled) { next.defaultTargetId = first.id }
    }

    func setSessionLoadBalancing(_ enabled: Bool) {
        var next = config
        next.sessionLoadBalancing = enabled
        commit(next, success: enabled ? "Codex & Antigravity: Balanced" : "Codex & Antigravity: Sticky")
    }

    // MARK: - Codex account snapshots and discovery

    func scheduleCodexSync() {
        guard !terminating else { return }
        needsCodexSync = true
        guard codexSyncTask == nil else { return }
        codexSyncTask = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(500))
            guard !Task.isCancelled, let self else { return }
            self.needsCodexSync = false
            await self.syncCodexAccountsFromStore()
            self.codexSyncTask = nil
            if self.needsCodexSync { self.scheduleCodexSync() }
        }
    }

    @discardableResult
    private func syncCodexAccountsFromStore() async -> Bool {
        let revision = UUID()
        codexReadRevision = revision
        let db = await Task.detached(priority: .utility) { [codexStore] in codexStore.loadDatabase() }.value
        guard revision == codexReadRevision, !terminating else { return false }
        applyCodexDatabase(db)
        return true
    }

    private struct PoolMember: Equatable {
        let id: String
        let enabled: Bool
        let tier: Int
        let auth: CodexAuthData
        init(_ account: CodexAccount) {
            id = account.id
            enabled = !account.disabled && !account.isAuthRevoked
            tier = account.tierScore
            auth = account.auth
        }
    }

    private func applyCodexDatabase(_ db: CodexAccountsDatabase) {
        if db.accounts.map(PoolMember.init) != codexAccounts.map(PoolMember.init) {
            poolGeneration = UUID()
            if discovering { trailingDiscovery = trailingDiscovery ?? true }
        }
        server?.updateCodexEligibility(db.accounts)
        let membershipChanged = codexAccounts.map(\.id) != db.accounts.map(\.id)
        if codexAccounts != db.accounts { codexAccounts = db.accounts }
        if membershipChanged { refreshBrowserProfiles() }
        if activeCodexAccountId != db.activeAccountId { activeCodexAccountId = db.activeAccountId }
        let auth = db.accounts.first(where: { $0.id == db.activeAccountId })?.auth ?? db.accounts.first?.auth
        if codexAuth != auth { codexAuth = auth }
    }

    private func refreshPoolQuietly() {
        Task {
            await refreshCodexQuotas(quiet: true)
            await refreshCodexModels()
        }
    }

    func refreshCodexPool() {
        Task {
            await syncCodexAccountsFromStore()
            guard !codexAccounts.isEmpty else { reloadCodexAuth(); return }
            await refreshCodexQuotas()
            await refreshCodexModels()
        }
    }

    func reloadCodexAuth() {
        Task {
            do {
                let saved = try await Task.detached { [codexStore] in
                    let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".codex/auth.json")
                    guard let auth = CodexAuthStore.parseCodexCLIAuthFile(url),
                          !auth.accessToken.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    return try codexStore.upsertAccount(auth: auth)
                }.value
                await syncCodexAccountsFromStore()
                flashBanner("Imported \(saved.displayEmail) from ~/.codex/auth.json")
                refreshPoolQuietly()
            } catch { reportError("Could not import ~/.codex/auth.json (missing, invalid or unsaved): \(error.localizedDescription)") }
        }
    }

    func signInCodexAccount(openBrowser: Bool = true, isolatedProfileAccountId: String? = nil) {
        guard !isSigningInCodex, !terminating else { return }
        let oauth = OAuthLoopbackServer(port: CodexAuthStore.oauthCallbackPort, callbackPath: "/auth/callback", redirectHost: "localhost")
        codexOAuthServer = oauth
        isSigningInCodex = true
        codexSignInTask = Task { [weak self] in
            defer {
                oauth.stopInBackground()
                if self?.codexOAuthServer === oauth {
                    self?.codexOAuthServer = nil
                    self?.codexSignInURL = nil
                    self?.isSigningInCodex = false
                    self?.codexSignInTask = nil
                }
            }
            do {
                try Task.checkCancellation()
                try await oauth.startInBackground()
                guard !Task.isCancelled, self?.codexOAuthServer === oauth else { return }
                let pkce = CodexPKCESession(redirectURI: oauth.redirectURI, state: oauth.state, forceLoginPrompt: isolatedProfileAccountId == nil)
                self?.codexSignInURL = pkce.authorizeURL
                self?.logSink(.step, "Waiting for ChatGPT OAuth sign-in on localhost:\(oauth.port)…")
                if let profile = isolatedProfileAccountId {
                    let url = pkce.authorizeURL
                    try await Task.detached { try CodexBrowserProfileManager.launchIsolatedBrowser(for: profile, url: url) }.value
                } else if openBrowser { NSWorkspace.shared.open(pkce.authorizeURL) }
                let code = try await oauth.waitForCode(timeoutSeconds: 240)
                guard !Task.isCancelled, self?.codexOAuthServer === oauth else { return }
                let auth = try await CodexAuthStore.exchangeOAuthCode(code: code, codeVerifier: pkce.codeVerifier, redirectURI: pkce.redirectURI)
                guard !Task.isCancelled, let self, self.codexOAuthServer === oauth else { return }
                if let profile = isolatedProfileAccountId,
                   self.codexAccounts.first(where: { $0.id == profile })?.matchesIdentity(of: auth) != true {
                    self.reportError("Signed-in account does not match the isolated profile")
                    return
                }
                let saved = try await Task.detached { [codexStore = self.codexStore] in try codexStore.upsertAccount(auth: auth) }.value
                await self.syncCodexAccountsFromStore()
                guard !Task.isCancelled, self.codexOAuthServer === oauth else { return }
                self.flashBanner("Added ChatGPT account \(saved.displayEmail)")
                self.refreshPoolQuietly()
            } catch {
                guard !Task.isCancelled, self?.codexOAuthServer === oauth else { return }
                self?.reportError("ChatGPT sign-in failed: \(error.localizedDescription)")
            }
        }
    }

    func cancelCodexSignIn() {
        codexSignInTask?.cancel()
        codexOAuthServer?.stopInBackground()
        codexOAuthServer = nil
        codexSignInTask = nil
        codexSignInURL = nil
        isSigningInCodex = false
    }

    func copyCodexSignInURL() {
        guard let url = codexSignInURL else { return }
        copy(url.absoluteString, success: "Copied ChatGPT login URL")
    }

    func refreshCodexQuotasIfStale(minInterval: TimeInterval = 60) async {
        if let last = lastCodexQuotaRefreshAt, Date().timeIntervalSince(last) < minInterval { return }
        await refreshCodexQuotas(quiet: true)
    }

    func refreshCodexQuotas(quiet: Bool = false) async {
        guard autoLoadEnabled, !terminating, !codexAccounts.isEmpty, !isRefreshingCodexQuotas else { return }
        isRefreshingCodexQuotas = true
        defer { isRefreshingCodexQuotas = false }
        let targets = codexAccounts.filter { !$0.isAuthRevoked && !$0.auth.accessToken.isEmpty }
        let skipped = codexAccounts.count - targets.count
        let now = Int64(Date().timeIntervalSince1970)
        let succeeded = await withTaskGroup(of: Bool.self) { [codexStore] group in
            for account in targets {
                group.addTask {
                    if !account.disabled, !account.auth.refreshToken.isEmpty, account.auth.expiresAt > 0,
                       account.auth.expiresAt <= now + 3 * 86_400 {
                        _ = try? await codexStore.ensureFreshAuth(forAccountId: account.id, forceRefresh: true, failedAccessToken: account.auth.accessToken)
                    }
                    let ok = (try? await codexStore.fetchUsage(forAccountId: account.id)) != nil
                    if !account.disabled { _ = try? await codexStore.fetchSupportedModels(forAccountId: account.id) }
                    return ok
                }
            }
            var count = 0
            for await ok in group where ok { count += 1 }
            return count
        }
        if succeeded > 0 { lastCodexQuotaRefreshAt = Date() }
        await syncCodexAccountsFromStore()
        let failed = targets.count - succeeded
        let message = "Codex quotas: \(succeeded)/\(targets.count) refreshed, \(failed) failed, \(skipped) skipped"
        if !quiet { flashBanner(message, isError: succeeded == 0 || failed > 0) }
        if !quiet || succeeded == 0 { logSink(succeeded == 0 ? .warning : .info, message) }
    }

    func refreshCodexQuota(for accountId: String) async {
        guard autoLoadEnabled else { return }
        do { _ = try await codexStore.fetchUsage(forAccountId: accountId) }
        catch { reportError("Codex quota refresh failed: \(error.localizedDescription)") }
        await syncCodexAccountsFromStore()
    }

    func refreshCodexModels(quiet: Bool = true) async {
        guard autoLoadEnabled, !terminating, !codexAccounts.isEmpty, config.codexEnabled || !quiet else { return }
        if discovering {
            trailingDiscovery = (trailingDiscovery ?? true) && quiet
            return
        }
        discovering = true
        defer {
            discovering = false
            if let next = trailingDiscovery {
                trailingDiscovery = nil
                Task { await refreshCodexModels(quiet: next) }
            }
        }
        let generation = poolGeneration
        do {
            let fetched = try await codexStore.fetchAvailableModels()
            guard await syncCodexAccountsFromStore() else {
                if !terminating { trailingDiscovery = (trailingDiscovery ?? true) && quiet }
                return
            }
            guard !terminating, generation == poolGeneration, !fetched.isEmpty, fetched != codexModels else { return }
            if codexAccounts.contains(where: { !$0.disabled && $0.tierScore >= 1000 }), fetched.count < codexModels.count,
               !fetched.contains(where: { $0.id.lowercased().contains("astra") }),
               codexModels.contains(where: { $0.id.lowercased().contains("astra") }) { return }
            codexModels = fetched
            server?.updateCodexModels(fetched)
            if canEditConfig { syncCatalog() }
            logSink(.success, "Synced \(fetched.count) Codex model(s) from ChatGPT")
            if !quiet { flashBanner("Codex catalog synced (\(fetched.count) models)") }
        } catch {
            await syncCodexAccountsFromStore()
            if !quiet { logSink(.warning, "Catalog refresh failed: \(error.localizedDescription)") }
        }
    }

    private func changeCodex(_ message: String, work: @escaping @Sendable (CodexAuthStore) throws -> Void) {
        Task {
            do {
                try await Task.detached { [codexStore] in try work(codexStore) }.value
                await syncCodexAccountsFromStore()
                flashBanner(message)
                await refreshCodexModels()
            } catch { reportError("Could not update Codex account: \(error.localizedDescription)") }
        }
    }

    func setActiveCodexAccount(id: String) {
        changeCodex("Updated preferred ChatGPT account") { try $0.setActiveAccount(id: id) }
    }

    func toggleCodexAccountDisabled(id: String) {
        guard let account = codexAccounts.first(where: { $0.id == id }) else { return }
        changeCodex(account.disabled ? "Resumed \(account.displayEmail)" : "Paused \(account.displayEmail)") {
            try $0.setAccountDisabled(id: id, disabled: !account.disabled)
        }
    }

    func removeCodexAccount(id: String) {
        changeCodex("Removed ChatGPT account") { try $0.removeAccount(id: id) }
    }

    func warmUpCodexAccount(id: String) async {
        guard autoLoadEnabled, warmingUpCodexIds.insert(id).inserted else { return }
        defer { warmingUpCodexIds.remove(id) }
        let result = await codexStore.warmUpAccount(forAccountId: id)
        await syncCodexAccountsFromStore()
        if result.success { flashBanner("Warmed up \(result.email) via \(result.model) (low)") }
        else { reportError("Warm-up failed for \(result.email): \(result.error ?? "HTTP \(result.statusCode)")") }
    }

    func warmUpAllCodexAccounts() async {
        guard autoLoadEnabled, !isWarmingUpAllCodex else { return }
        let ids = codexAccounts.filter { $0.isHealthyForUse() && !warmingUpCodexIds.contains($0.id) }.map(\.id)
        guard !ids.isEmpty else { flashBanner("No ready ChatGPT accounts to warm up", isError: true); return }
        isWarmingUpAllCodex = true
        warmingUpCodexIds.formUnion(ids)
        defer {
            warmingUpCodexIds.subtract(ids)
            isWarmingUpAllCodex = false
        }
        let ok = await withTaskGroup(of: Bool.self) { [codexStore] group in
            for id in ids { group.addTask { await codexStore.warmUpAccount(forAccountId: id).success } }
            var count = 0
            for await success in group where success { count += 1 }
            return count
        }
        await syncCodexAccountsFromStore()
        let message = "Warmed up \(ok)/\(ids.count) ChatGPT accounts (\(ids.count - ok) failed)"
        logSink(ok == ids.count ? .success : .warning, message)
        flashBanner(message, isError: ok != ids.count)
    }

    // MARK: - Codex portability and vault

    private func exportCodex(id: String?, url: URL?) {
        let account = codexAccounts.first { $0.id == id }
        guard id == nil || account != nil else { return }
        Task {
            do {
                let data = try await Task.detached { [codexStore] in
                    let data = try account.map(CodexAuthStore.exportSingleAccountJSON) ?? codexStore.exportAllAccountsJSON()
                    if let url { try SystemOps.atomicReplace(path: url.path, data: data, mode: 0o600) }
                    return data
                }.value
                if let url { flashBanner("Exported Codex JSON to \(url.lastPathComponent) (0600)") }
                else if NSPasteboard.general.copyConcealed(String(decoding: data, as: UTF8.self)) {
                    flashBanner("Copied Codex account JSON to clipboard")
                } else { reportError("Could not copy Codex account JSON") }
            } catch { reportError("Export failed: \(error.localizedDescription)") }
        }
    }

    func copyCodexAccountExportJSON(id: String) { exportCodex(id: id, url: nil) }
    func exportCodexAccountJSON(id: String, to url: URL) { exportCodex(id: id, url: url) }
    func copyAllCodexAccountsExportJSON() { exportCodex(id: nil, url: nil) }
    func exportAllCodexAccountsJSON(to url: URL) { exportCodex(id: nil, url: url) }

    func importCodexAccounts(_ text: String) async -> Bool {
        do {
            let imported = try await Task.detached { [codexStore] in try codexStore.importAccounts(from: Data(text.utf8)) }.value
            guard !imported.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            await syncCodexAccountsFromStore()
            flashBanner("Imported \(imported.count) ChatGPT account(s)")
            if isRefreshingCodexQuotas {
                Task {
                    for account in imported { await refreshCodexQuota(for: account.id) }
                    await refreshCodexModels()
                }
            } else { refreshPoolQuietly() }
            return true
        } catch { reportError("Codex import failed: \(error.localizedDescription)"); return false }
    }

    // Mirror credential(forAccountId:email:) over the published snapshot. Never acquire a file lock in SwiftUI body.
    func vaultCredential(for account: CodexAccount) -> CodexLoginCredential? {
        if let scoped = vaultEntries.first(where: { $0.accountId == account.id }) { return scoped }
        guard let email = account.auth.email?.trimmingCharacters(in: .whitespacesAndNewlines), email.contains("@") else { return nil }
        return vaultEntries.first { $0.accountId == nil && $0.email.caseInsensitiveCompare(email) == .orderedSame }
    }

    private func changeVault(_ work: @escaping @Sendable (CodexVaultStore) throws -> String) async -> Bool {
        do {
            let message = try await Task.detached { [codexVaultStore] in try work(codexVaultStore) }.value
            let revision = UUID()
            vaultRevision = revision
            let all = await Task.detached { [codexVaultStore] in codexVaultStore.loadAll() }.value
            if revision == vaultRevision { vaultEntries = all }
            flashBanner(message)
            return true
        } catch { reportError("Could not update vault: \(error.localizedDescription)"); return false }
    }

    func saveCodexVaultCredential(_ credential: CodexLoginCredential) {
        guard let id = credential.accountId, codexAccounts.contains(where: { $0.id == id }) else { return }
        Task {
            _ = await changeVault { store in
                try store.upsert(credential)
                return "Saved local credentials (0600)"
            }
        }
    }

    func importCodexVaultLines(_ text: String) async -> Bool {
        await changeVault { store in
            let parsed = CodexVaultStore.parseVendorLines(text)
            guard !parsed.isEmpty else { throw CocoaError(.fileReadCorruptFile) }
            let count = try store.upsertMany(parsed)
            return "Saved \(count) account(s) to local vault (0600)"
        }
    }

    func deleteCodexVaultCredential(for account: CodexAccount) {
        Task {
            _ = await changeVault { store in
                if let entry = store.credential(forAccountId: account.id, email: account.auth.email), entry.accountId == nil {
                    try store.remove(email: entry.email)
                } else { try store.remove(accountId: account.id) }
                return "Removed local credentials"
            }
        }
    }

    func refreshBrowserProfiles() {
        guard autoLoadEnabled, !terminating else { return }
        let revision = UUID()
        profileRevision = revision
        let ids = codexAccounts.map(\.id)
        Task {
            let profiles = await Task.detached(priority: .utility) {
                Set(ids.filter { CodexBrowserProfileManager.hasBrowserProfileData(for: $0) })
            }.value
            if revision == profileRevision { browserProfiles = profiles }
        }
    }

    func hasBrowserProfileData(for account: CodexAccount) -> Bool {
        browserProfiles.contains(account.id)
    }

    func openCodexBrowserProfile(for accountId: String) {
        guard let account = codexAccounts.first(where: { $0.id == accountId }) else { return }
        Task {
            do {
                try await Task.detached {
                    try CodexBrowserProfileManager.launchIsolatedBrowser(for: accountId, url: URL(string: "https://chatgpt.com")!)
                }.value
                flashBanner("Opened isolated Chrome profile for \(account.displayEmail)")
            } catch { reportError(error.localizedDescription) }
        }
    }

    // MARK: - Providers and routing

    func updateDefaultTarget(_ id: String) {
        var next = config
        next.defaultTargetId = id
        commit(next, setDefault: true)
    }

    func updateAPIKey(_ key: String, requireAuth: Bool) {
        var next = config
        next.apiKey = key.trimmingCharacters(in: .whitespacesAndNewlines)
        next.requireAuth = requireAuth
        guard next.hasValidAuthentication else { reportError("Use a nonempty, non-default proxy API key."); return }
        commit(next, success: "Proxy authentication updated")
    }

    func addProvider(_ provider: CustomAPIProvider) {
        guard provider.isValidBaseURL else { reportError("Invalid provider URL"); return }
        var next = config
        next.providers.append(provider)
        commit(next, success: "Added custom provider '\(provider.name)'")
    }

    func updateProvider(_ provider: CustomAPIProvider) {
        guard provider.isValidBaseURL else { reportError("Invalid provider URL"); return }
        guard let index = config.providers.firstIndex(where: { $0.id == provider.id }) else { return }
        var next = config
        next.providers[index] = provider
        commit(next, success: "Updated '\(provider.name)' (\(provider.allConfiguredModels.count) models)")
    }

    func fetchModels(forProviderId id: String) async {
        guard let provider = config.providers.first(where: { $0.id == id }), provider.isValidBaseURL,
              fetchingProviderIds.insert(id).inserted else { return }
        defer { fetchingProviderIds.remove(id) }
        do {
            let discovered = try await provider.fetchAvailableModels()
            guard canEditConfig, config.providers.first(where: { $0.id == id }) == provider else {
                logSink(.info, "Discarded discovery result after provider configuration changed")
                return
            }
            guard !discovered.isEmpty else { flashBanner("No models returned from \(provider.name)", isError: true); return }
            var updated = provider
            updated.models = discovered
            if updated.defaultModel.isEmpty { updated.defaultModel = discovered[0] }
            updateProvider(updated)
        } catch { reportError("Failed to fetch models from \(provider.name): \(error.localizedDescription)") }
    }

    func toggleProvider(id: String) {
        guard let index = config.providers.firstIndex(where: { $0.id == id }) else { return }
        var next = config
        next.providers[index].enabled.toggle()
        if !next.providers[index].enabled { reassignDefault(&next, disabling: id) }
        commit(next)
    }

    func deleteProvider(id: String) {
        var next = config
        next.providers.removeAll { $0.id == id }
        next.modelRoutes.removeAll { $0.targetId == id }
        reassignDefault(&next, disabling: id)
        commit(next, success: "Removed custom provider '\(targetDisplayName(id))'")
    }

    func addRoute(_ rule: ModelRouteRule) {
        var next = config
        next.modelRoutes.append(rule)
        commit(next, success: "Added route '\(rule.pattern)' → \(targetDisplayName(rule.targetId))")
    }

    func deleteRoute(id: String) {
        var next = config
        next.modelRoutes.removeAll { $0.id == id }
        commit(next)
    }

    func targetDisplayName(_ id: String) -> String {
        if id == ProxyConfig.antigravityTargetId { return "Antigravity Pool" }
        if id == ProxyConfig.codexTargetId { return "Native Codex" }
        return config.providers.first(where: { $0.id == id })?.name ?? id
    }

    func clearLogs() { recentLogs.removeAll() }

    // MARK: - Serialized external client file operations

    private enum Client: String, CaseIterable, Sendable {
        case claude = "Claude Code", openCode = "OpenCode", pi = "Pi"

        func linked(port: Int) -> Bool {
            switch self {
            case .claude: ClientConfigHelper.isClaudeCodeConfiguredForProxy(port: port)
            case .openCode: ClientConfigHelper.isOpenCodeConfiguredForProxy(port: port)
            case .pi: ClientConfigHelper.isPiConfiguredForProxy(port: port)
            }
        }

        func reset() throws {
            switch self {
            case .claude: try ClientConfigHelper.resetClaudeCodeToPro()
            case .openCode: try ClientConfigHelper.resetOpenCode()
            case .pi: try ClientConfigHelper.resetPi()
            }
        }

        func apply(_ config: ProxyConfig, url: String, models: [CatalogModel], preserve: Bool, activate: Bool) throws {
            let model = config.activeDefaultModel
            switch self {
            case .claude:
                try ClientConfigHelper.applyToClaudeCode(baseURL: url, apiKey: config.apiKey, model: model,
                                                         models: models, preserveExistingModel: preserve)
            case .openCode:
                try ClientConfigHelper.applyToOpenCode(baseURL: url, apiKey: config.apiKey, defaultModel: model,
                    models: models, preserveExistingModel: preserve, preserveExternalDefault: !activate)
            case .pi:
                try ClientConfigHelper.applyToPi(baseURL: url, apiKey: config.apiKey, defaultModel: model,
                    models: models, preserveExistingModel: preserve, preserveExternalDefault: !activate)
            }
        }
    }

    private func syncCatalog(previousPort: Int? = nil, setDefault: Bool = false) {
        lastCatalogModelIds = catalog.map(\.id)
        editClients(syncFrom: previousPort ?? config.port, setDefault: setDefault)
    }

    private func editClients(_ explicit: Client? = nil, reset: Bool = false, syncFrom: Int? = nil, setDefault: Bool = false) {
        guard autoLoadEnabled, !terminating, configError == nil, explicit == nil || canEditConfig else { return }
        let revision = UUID()
        clientRevision = revision
        let activate = explicit != nil || setDefault
        let preserve = !activate && (lastSyncedDefault == nil || config.activeDefaultModel == lastSyncedDefault)
        if syncFrom != nil { lastSyncedDefault = config.activeDefaultModel }
        clientQueue.async { [weak self, config, baseURL, catalog] in
            var errors: [String] = []
            for client in Client.allCases {
                guard explicit == client || syncFrom.map({ client.linked(port: $0) }) == true else { continue }
                do {
                    if reset { try client.reset() }
                    else { try client.apply(config, url: baseURL, models: catalog, preserve: preserve, activate: activate) }
                } catch { errors.append("\(client.rawValue): \(error.localizedDescription)") }
            }
            let linked = Client.allCases.filter { $0.linked(port: config.port) }
            DispatchQueue.main.async { [weak self, errors] in
                guard let self else { return }
                if !errors.isEmpty { self.reportError(errors.joined(separator: "; ")) }
                else if let explicit { self.flashBanner("\(reset ? "Reset" : "Configured") \(explicit.rawValue)") }
                guard self.clientRevision == revision else { return }
                self.isClaudeCodeLinked = linked.contains(.claude)
                self.isOpenCodeLinked = linked.contains(.openCode)
                self.isPiLinked = linked.contains(.pi)
            }
        }
    }

    func refreshClientStatuses() { if canEditConfig { editClients() } }
    func applyToClaudeCode() { editClients(.claude) }
    func resetClaudeCodeToPro() { editClients(.claude, reset: true) }
    func applyToOpenCode() { editClients(.openCode) }
    func resetOpenCode() { editClients(.openCode, reset: true) }
    func applyToPi() { editClients(.pi) }
    func resetPi() { editClients(.pi, reset: true) }

    func copyBaseURL() { copy("\(baseURL)/v1", success: "Copied \(baseURL)/v1") }

    private func copy(_ text: String, success: String) {
        NSPasteboard.general.clearContents()
        guard NSPasteboard.general.setString(text, forType: .string) else { reportError("Clipboard write failed"); return }
        flashBanner(success)
    }

    private func reportError(_ message: String) {
        logSink(.error, message)
        flashBanner(message, isError: true)
    }

    private func flashBanner(_ text: String, isError: Bool = false) {
        let next = ProxyBanner(message: text, isError: isError)
        banner = next
        Task { [weak self] in
            try? await Task.sleep(for: .seconds(isError ? 6 : 4))
            if self?.banner?.id == next.id { self?.banner = nil }
        }
    }
}
