import SwiftUI
import AppKit
import OpenAGCore

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate {
    static weak var coordinator: AppCoordinator?
    private var terminating = false

    func applicationShouldTerminate(_ sender: NSApplication) -> NSApplication.TerminateReply {
        guard let coordinator = Self.coordinator else { return .terminateNow }
        guard !terminating else { return .terminateLater }
        terminating = true
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(10)) } catch { return }
            fputs("Shutdown timed out; pending writes may not have completed.\n", stderr)
            finishTermination(sender)
        }
        Task {
            if coordinator.accounts.isSigningIn { coordinator.accounts.cancelOAuthSignIn() }
            await coordinator.proxy.shutdownForAppTermination()
            await coordinator.stats.flushForTermination()
            await OAuthLoopbackServer.drainLifecycle()
            timeout.cancel()
            finishTermination(sender)
        }
        return .terminateLater
    }

    private func finishTermination(_ sender: NSApplication) {
        guard terminating else { return }
        terminating = false
        sender.reply(toApplicationShouldTerminate: true)
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}

// Default store paths can acquire the cross-process migration lock. Resolve them before
// constructing the engines, without blocking either the window or menu bar on that lock.
@MainActor
private final class AppBootstrap: ObservableObject {
    @Published private(set) var coordinator: AppCoordinator?

    init() {
        Task {
            let stores = await Task.detached(priority: .userInitiated) {
                (AccountStore(), UsageStatsStore(), ProxyConfigStore(), CodexAuthStore(), CodexVaultStore())
            }.value
            coordinator = AppCoordinator(accounts: stores.0, stats: stores.1, config: stores.2, codex: stores.3, vault: stores.4)
        }
    }
}

@MainActor
final class AppCoordinator: ObservableObject {
    let patcher: PatcherEngine
    let accounts: AccountsEngine
    let proxy: ProxyEngine
    let stats: StatsEngine

    init(accounts: AccountStore, stats: UsageStatsStore, config: ProxyConfigStore, codex: CodexAuthStore, vault: CodexVaultStore) {
        let p = PatcherEngine()
        let a = AccountsEngine(store: accounts, logSink: { [weak p] level, msg in
            p?.log(level, msg)
        })
        let st = StatsEngine(store: stats, logSink: { [weak p] level, msg in
            p?.log(level, msg)
        })
        let px = ProxyEngine(
            store: config, codexStore: codex, codexVaultStore: vault,
            initialAccounts: a.accounts,
            logSink: { [weak p] level, msg in
                p?.log(level, msg)
            },
            onAccountTokenRefreshedWithExpected: { [weak a] updated, original, rejected in
                await a?.persistUpdatedToken(updated, expectedRefreshToken: original, expectedAccessToken: rejected)
            }
        )
        px.onRequestLogged = { [weak st] entry in
            st?.record(log: entry)
        }
        px.syncAccounts(a.accounts)
        a.onAccountsChanged = { [weak px] list in
            px?.syncAccounts(list)
        }

        self.patcher = p
        self.accounts = a
        self.proxy = px
        self.stats = st
        AppDelegate.coordinator = self
    }
}

private enum MenuBarTrayImageRenderer {
    private static let barHeight: CGFloat = 22

    static func renderStacked(symbolName: String, text: String) -> NSImage {
        let font = NSFont.monospacedDigitSystemFont(ofSize: 9.5, weight: .medium)
        let attrs: [NSAttributedString.Key: Any] = [
            .font: font,
            .foregroundColor: NSColor.black
        ]
        let attrText = NSAttributedString(string: text, attributes: attrs)
        let textSize = attrText.size()

        let symCfg = NSImage.SymbolConfiguration(pointSize: 9.0, weight: .semibold)
        let sym = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(symCfg)
        let symSize = sym?.size ?? NSSize(width: 9, height: 10)

        let width = max(24, ceil(max(textSize.width, symSize.width)) + 2)
        let image = NSImage(size: NSSize(width: width, height: barHeight), flipped: false) { _ in
            if let sym {
                let iconX = ((width - symSize.width) / 2.0).rounded()
                let iconRect = NSRect(x: iconX, y: 11.0, width: symSize.width, height: symSize.height)
                sym.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1.0)
            }
            let textX = ((width - textSize.width) / 2.0).rounded()
            attrText.draw(at: NSPoint(x: textX, y: 0.5))
            return true
        }
        image.isTemplate = true
        return image
    }

    static func renderDualStacked(symbolName: String, topText: String, bottomText: String) -> NSImage {
        let topFont = NSFont.monospacedDigitSystemFont(ofSize: 9.0, weight: .medium)
        let bottomFont = NSFont.monospacedDigitSystemFont(ofSize: 8.5, weight: .regular)
        let topAttr = NSAttributedString(string: topText, attributes: [
            .font: topFont,
            .foregroundColor: NSColor.black
        ])
        let bottomAttr = NSAttributedString(string: bottomText, attributes: [
            .font: bottomFont,
            .foregroundColor: NSColor.black.withAlphaComponent(0.76)
        ])
        let topSize = topAttr.size()
        let bottomSize = bottomAttr.size()
        let colW = ceil(max(topSize.width, bottomSize.width))

        let symCfg = NSImage.SymbolConfiguration(pointSize: 11.5, weight: .medium)
        let sym = NSImage(systemSymbolName: symbolName, accessibilityDescription: nil)?
            .withSymbolConfiguration(symCfg)
        let symSize = sym?.size ?? NSSize(width: 11, height: 12)

        let gap: CGFloat = 2.0
        let width = ceil(symSize.width + gap + colW + 2)
        let image = NSImage(size: NSSize(width: width, height: barHeight), flipped: false) { _ in
            if let sym {
                let iconY = ((barHeight - symSize.height) / 2.0).rounded()
                let iconRect = NSRect(x: 1, y: iconY, width: symSize.width, height: symSize.height)
                sym.draw(in: iconRect, from: .zero, operation: .sourceOver, fraction: 1.0)
            }
            let colX = symSize.width + gap + 1
            let topX = colX + ((colW - topSize.width) / 2.0).rounded()
            let bottomX = colX + ((colW - bottomSize.width) / 2.0).rounded()
            topAttr.draw(at: NSPoint(x: topX, y: 10.5))
            bottomAttr.draw(at: NSPoint(x: bottomX, y: 0.5))
            return true
        }
        image.isTemplate = true
        return image
    }
}

private struct MenuBarIconLabel: View {
    @ObservedObject var accounts: AccountsEngine
    @ObservedObject var proxy: ProxyEngine
    @AppStorage(TrayQuotaDisplayMode.storageKey) private var displayModeRaw: String = TrayQuotaDisplayMode.window5h.rawValue

    var body: some View {
        let symbolName = proxy.isRunning ? "bolt.shield.fill" : "bolt.shield"
        let mode = TrayQuotaDisplayMode(rawValue: displayModeRaw) ?? .window5h
        if let active = accounts.activeCLIAccount,
           let quotaText = active.trayQuotaText(mode: mode) {
            if mode == .dual,
               let w5 = active.primaryWindowPercentages.window5h,
               let w7 = active.primaryWindowPercentages.weekly7d {
                Image(nsImage: MenuBarTrayImageRenderer.renderDualStacked(
                    symbolName: symbolName,
                    topText: "\(w5)%",
                    bottomText: "\(w7)%"
                ))
            } else {
                Image(nsImage: MenuBarTrayImageRenderer.renderStacked(
                    symbolName: symbolName,
                    text: quotaText
                ))
            }
        } else {
            Image(systemName: symbolName)
        }
    }
}

@main
struct OpenAGManagerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var bootstrap = AppBootstrap()

    init() {
        if let idx = CommandLine.arguments.firstIndex(of: "--render-screenshots") {
            do {
                guard idx + 1 < CommandLine.arguments.count else { throw POSIXError(.EINVAL) }
                try DemoScreenshotRenderer.renderAll(to: CommandLine.arguments[idx + 1])
                exit(0)
            } catch {
                fputs("Screenshot rendering failed: \(error.localizedDescription)\n", stderr)
                exit(1)
            }
        }
        if CommandLine.arguments.contains("--probe") {
            Self.runHeadlessProbe()
            exit(0)
        }
        if CommandLine.arguments.contains("--accounts-check") {
            let sem = DispatchSemaphore(value: 0)
            Task.detached {
                await Self.runHeadlessAccountsCheck()
                sem.signal()
            }
            sem.wait()
            exit(0)
        }
    }

    var body: some Scene {
        Window("Open AGManager", id: "main") {
            if let coordinator = bootstrap.coordinator {
                ContentView(
                    patcher: coordinator.patcher,
                    accounts: coordinator.accounts,
                    proxy: coordinator.proxy,
                    stats: coordinator.stats
                )
            } else {
                ProgressView("Loading local stores…").frame(minWidth: 780, minHeight: 700)
            }
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 780, height: 700)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .appInfo) {
                Button("Rescan Patcher Targets") {
                    Task { await bootstrap.coordinator?.patcher.rescanAll() }
                }
                .keyboardShortcut("r", modifiers: .command)

                Button("Refresh All Account Quotas") {
                    Task { await bootstrap.coordinator?.accounts.refreshAllQuotas() }
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])

                Button("Smart Rotate CLI Account") {
                    Task { await bootstrap.coordinator?.accounts.smartRotateCLI() }
                }
                .keyboardShortcut("k", modifiers: [.command, .shift])
            }
        }

        MenuBarExtra {
            if let coordinator = bootstrap.coordinator {
                MenuBarView(accounts: coordinator.accounts, proxy: coordinator.proxy)
            } else { ProgressView().padding() }
        } label: {
            if let coordinator = bootstrap.coordinator {
                MenuBarIconLabel(accounts: coordinator.accounts, proxy: coordinator.proxy)
            } else { Image(systemName: "bolt.shield") }
        }
        .menuBarExtraStyle(.window)
    }

    private static func runHeadlessProbe() {
        let totalStart = CFAbsoluteTimeGetCurrent()
        for kind in TargetKind.allCases {
            let t0 = CFAbsoluteTimeGetCurrent()
            let path = SystemOps.discoverPath(for: kind, customPath: nil)
            var status = "not_found"
            if let path {
                switch kind {
                case .agy:
                    if let data = try? Data(contentsOf: URL(fileURLWithPath: path)) {
                        let matches = Gates.cliGates.compactMap { $0.evaluate(in: data) }
                        status = matches.map { m in
                            switch m.kind {
                            case .patched(let offs): return "patched(\(m.gateName) @ \(offs.map { "0x" + String($0, radix: 16) }.joined(separator: ",")))"
                            case .unpatched(let offs): return "unpatched(\(m.gateName) @ \(offs.map { "0x" + String($0, radix: 16) }.joined(separator: ",")))"
                            }
                        }.joined(separator: "; ")
                        if status.isEmpty { status = "no_match" }
                    }
                case .manager:
                    if let data = try? Data(contentsOf: URL(fileURLWithPath: path)),
                       let m = Gates.managerGates.lazy.compactMap({ $0.evaluate(in: data) }).first {
                        switch m.kind {
                        case .patched(let offs):
                            status = "patched(\(m.gateName) @ \(offs.map { "0x" + String($0, radix: 16) }.joined(separator: ",")))"
                        case .unpatched(let offs):
                            status = "unpatched(\(m.gateName) @ \(offs.map { "0x" + String($0, radix: 16) }.joined(separator: ",")))"
                        }
                    } else {
                        status = "no_match"
                    }
                case .ide:
                    if let content = try? String(contentsOfFile: path, encoding: .utf8) {
                        if content.contains(Gates.ideDone) {
                            status = "patched"
                        } else {
                            status = content.range(of: Gates.idePattern, options: .regularExpression) == nil ? "no_match" : "unpatched"
                        }
                    }
                }
            }
            let ms = Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)
            let locked = path.map { SystemOps.isWriteLocked($0) } ?? false
            print("\(kind.rawValue): path=\(path ?? "nil") status=\(status) locked=\(locked) time=\(ms)ms")
        }
        let totalMs = Int((CFAbsoluteTimeGetCurrent() - totalStart) * 1000)
        print("TOTAL: \(totalMs)ms")
    }

    private nonisolated static func runHeadlessAccountsCheck() async {
        let store = AccountStore()
        do {
            let res = try store.importFromAntigravityTools()
            print("IMPORT: added=\(res.imported) updated=\(res.updated) total=\(res.total)")
        } catch {
            print("IMPORT_ERROR: \(error.localizedDescription)")
        }
        let activeSnap = CLICredentialStore.readCurrentCLICredentials()
        var db: AccountsDatabase
        do { db = try store.loadChecked() }
        catch { print("LOAD_ERROR: \(error.localizedDescription)"); return }
        print("CLI_KEYCHAIN_PRESENT: \(activeSnap != nil)")

        let expectedTokens = Dictionary(db.accounts.map { ($0.id, $0.token.refreshToken) }, uniquingKeysWith: { first, _ in first })
        var rejected: [String: String] = [:]
        for i in db.accounts.indices {
            var acc = db.accounts[i]
            let isActive = (activeSnap?.refreshToken == acc.token.refreshToken)
            do {
                var tok = acc.token
                if tok.isExpiredOrExpiringSoon {
                    tok = try await GoogleAPIClient.refreshAccessToken(refreshToken: tok.refreshToken)
                    acc.token = tok
                }
                let q: AccountQuota
                do {
                    q = try await GoogleAPIClient.fetchQuota(accessToken: tok.accessToken, preserving: acc.quota)
                } catch GoogleAPIError.unauthorized {
                    acc.token = try await GoogleAPIClient.refreshAccessToken(refreshToken: tok.refreshToken)
                    rejected[acc.id] = db.accounts[i].token.accessToken
                    q = try await GoogleAPIClient.fetchQuota(accessToken: acc.token.accessToken, preserving: acc.quota)
                }
                acc.quota = q
                acc.lastError = (q.isForbidden && !q.needsVerification) ? (q.forbiddenReason ?? "Forbidden (403)") : nil
                acc.lastErrorAt = acc.lastError == nil ? nil : Int64(Date().timeIntervalSince1970)
                acc.authResultAt = Int64(Date().timeIntervalSince1970)
                db.accounts[i] = acc
                let groupSummary = q.quotaGroups.map { g in
                    let minPct = g.buckets.map(\.percentage).min() ?? 0
                    return "\(g.displayName)=\(minPct)%"
                }.joined(separator: ", ")
                print("ACCOUNT: \(acc.email) tier=\(acc.normalizedTier ?? "nil") active=\(isActive) forbidden=\(q.isForbidden) groups=[\(groupSummary)] models=\(q.models.count)")
            } catch {
                let permanent = AccountsEngine.isPermanentAuthError(error)
                if acc.quota == nil || permanent {
                    acc.lastError = error.localizedDescription
                    acc.lastErrorAt = permanent ? Int64(Date().timeIntervalSince1970) : nil
                }
                db.accounts[i] = acc
                print("ACCOUNT: \(acc.email) active=\(isActive) ERROR=\(error.localizedDescription)")
            }
        }
        do {
            let result = try store.mergeExistingChecked(db.accounts, expectedRefreshTokens: expectedTokens, expectedAccessTokens: rejected)
            if !result.conflictedIDs.isEmpty { print("SAVE_CONFLICT: \(result.conflictedIDs.count) account(s)") }
        } catch { print("SAVE_ERROR: \(error.localizedDescription)") }
    }
}
