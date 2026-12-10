import SwiftUI
import AppKit
import OpenAGCore

final class AppDelegate: NSObject, NSApplicationDelegate {
    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.activate(ignoringOtherApps: true)
    }

    func applicationShouldTerminateAfterLastWindowClosed(_ sender: NSApplication) -> Bool {
        false
    }
}

@MainActor
final class AppCoordinator: ObservableObject {
    let patcher: PatcherEngine
    let accounts: AccountsEngine
    let proxy: ProxyEngine
    let stats: StatsEngine

    init() {
        let p = PatcherEngine()
        let a = AccountsEngine(logSink: { [weak p] level, msg in
            p?.log(level, msg)
        })
        let st = StatsEngine(logSink: { [weak p] level, msg in
            p?.log(level, msg)
        })
        let px = ProxyEngine(
            logSink: { [weak p] level, msg in
                p?.log(level, msg)
            },
            onAccountTokenRefreshed: { [weak a] updated in
                Task { @MainActor [weak a] in
                    a?.persistUpdatedToken(updated)
                }
            }
        )
        px.onRequestLogged = { [weak st] entry in
            st?.record(log: entry)
        }
        px.syncAccounts(a.accounts)
        a.onAccountsChanged = { [weak px] list in
            px?.syncAccounts(list)
        }
        if px.config.autoStart {
            px.startServer()
        }

        self.patcher = p
        self.accounts = a
        self.proxy = px
        self.stats = st
    }
}

private struct MenuBarIconLabel: View {
    @ObservedObject var accounts: AccountsEngine
    @ObservedObject var proxy: ProxyEngine
    @AppStorage(TrayQuotaDisplayMode.storageKey) private var displayModeRaw: String = TrayQuotaDisplayMode.window5h.rawValue

    var body: some View {
        let mode = TrayQuotaDisplayMode(rawValue: displayModeRaw) ?? .window5h
        let quotaText = accounts.activeCLIAccount?.trayQuotaText(mode: mode)
        HStack(spacing: 4) {
            Image(systemName: proxy.isRunning ? "bolt.shield.fill" : "bolt.shield")
            if let quotaText {
                Text(quotaText)
                    .monospacedDigit()
            }
        }
    }
}

@main
struct OpenAGManagerApp: App {
    @NSApplicationDelegateAdaptor(AppDelegate.self) var appDelegate
    @StateObject private var coordinator = AppCoordinator()

    init() {
        if let idx = CommandLine.arguments.firstIndex(of: "--render-screenshots"),
           idx + 1 < CommandLine.arguments.count {
            let outDir = CommandLine.arguments[idx + 1]
            DemoScreenshotRenderer.renderAll(to: outDir)
            exit(0)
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
            ContentView(
                patcher: coordinator.patcher,
                accounts: coordinator.accounts,
                proxy: coordinator.proxy,
                stats: coordinator.stats
            )
        }
        .windowResizability(.contentMinSize)
        .defaultSize(width: 780, height: 700)
        .commands {
            CommandGroup(replacing: .newItem) {}
            CommandGroup(after: .appInfo) {
                Button("Rescan Patcher Targets") {
                    Task { await coordinator.patcher.rescanAll() }
                }
                .keyboardShortcut("r", modifiers: .command)

                Button("Refresh All Account Quotas") {
                    Task { await coordinator.accounts.refreshAllQuotas() }
                }
                .keyboardShortcut("r", modifiers: [.command, .shift])

                Button("Smart Rotate CLI Account") {
                    Task { await coordinator.accounts.smartRotateCLI() }
                }
                .keyboardShortcut("k", modifiers: [.command, .shift])
            }
        }

        MenuBarExtra {
            MenuBarView(accounts: coordinator.accounts, proxy: coordinator.proxy)
        } label: {
            MenuBarIconLabel(accounts: coordinator.accounts, proxy: coordinator.proxy)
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
                        status = content.contains(Gates.ideDone) ? "patched" : "unpatched"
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
        var db = store.load()
        print("CLI_KEYCHAIN_PRESENT: \(activeSnap != nil)")

        for i in db.accounts.indices {
            var acc = db.accounts[i]
            let isActive = (activeSnap?.refreshToken == acc.token.refreshToken)
            do {
                var tok = acc.token
                if tok.isExpiredOrExpiringSoon {
                    tok = try await GoogleAPIClient.refreshAccessToken(refreshToken: tok.refreshToken)
                    acc.token = tok
                }
                let q = try await GoogleAPIClient.fetchQuota(accessToken: tok.accessToken)
                acc.quota = q
                acc.lastError = q.isForbidden ? (q.forbiddenReason ?? "Forbidden") : nil
                db.accounts[i] = acc
                let groupSummary = q.quotaGroups.map { g in
                    let minPct = g.buckets.map(\.percentage).min() ?? 0
                    return "\(g.displayName)=\(minPct)%"
                }.joined(separator: ", ")
                print("ACCOUNT: \(acc.email) tier=\(acc.normalizedTier ?? "nil") active=\(isActive) forbidden=\(q.isForbidden) groups=[\(groupSummary)] models=\(q.models.count)")
            } catch {
                acc.lastError = error.localizedDescription
                db.accounts[i] = acc
                print("ACCOUNT: \(acc.email) active=\(isActive) ERROR=\(error.localizedDescription)")
            }
        }
        try? store.save(db)
    }
}
