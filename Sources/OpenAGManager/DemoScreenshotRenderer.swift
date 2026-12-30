import SwiftUI
import AppKit
import OpenAGCore

private final class KeyRenderWindow: NSWindow {
    override var canBecomeKey: Bool { true }
    override var canBecomeMain: Bool { true }
}

@MainActor
private final class ScreenshotRenderDelegate: NSObject, NSApplicationDelegate {
    let outputDir: String
    private var didStart = false
    private(set) var result: Result<Void, Error> = .failure(CancellationError())

    init(outputDir: String) {
        self.outputDir = outputDir
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.regular)
        NSApp.appearance = NSAppearance(named: .darkAqua)
        NSRunningApplication.current.activate(options: [.activateAllWindows, .activateIgnoringOtherApps])
        NSApp.activate(ignoringOtherApps: true)
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.35) { [weak self] in
            self?.runCapture()
        }
    }

    func applicationDidBecomeActive(_ notification: Notification) {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in
            self?.runCapture()
        }
    }

    private func runCapture() {
        guard !didStart else { return }
        didStart = true
        result = Result { try DemoScreenshotRenderer.captureAllNow(to: outputDir) }
        NSApp.stop(nil)
        // Wake AppKit's event wait so run() returns to the command-line caller.
        if let wake = NSEvent.otherEvent(with: .applicationDefined, location: .zero, modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, subtype: 0, data1: 0, data2: 0) {
            NSApp.postEvent(wake, atStart: true)
        }
    }
}

@MainActor
enum DemoScreenshotRenderer {
    static func renderAll(to outputDir: String) throws {
        let app = NSApplication.shared
        let delegate = ScreenshotRenderDelegate(outputDir: outputDir)
        app.delegate = delegate
        app.setActivationPolicy(.regular)
        app.run()
        try delegate.result.get()
    }

    fileprivate static func captureAllNow(to outputDir: String) throws {
        let outURL = URL(fileURLWithPath: outputDir, isDirectory: true)
        try FileManager.default.createDirectory(at: outURL, withIntermediateDirectories: true)

        let (patcher, accounts, proxy, stats, demoDir) = try makeDemoEngines()
        defer { try? FileManager.default.removeItem(at: demoDir) }

        try renderView(
            ContentView(patcher: patcher, accounts: accounts, proxy: proxy, stats: stats, initialTab: .accounts, showLog: false),
            size: CGSize(width: 820, height: 810),
            to: outURL.appendingPathComponent("accounts.png")
        )

        try renderView(
            ContentView(patcher: patcher, accounts: accounts, proxy: proxy, stats: stats, initialTab: .proxy, showLog: false),
            size: CGSize(width: 820, height: 760),
            to: outURL.appendingPathComponent("proxy.png")
        )

        try renderView(
            ContentView(patcher: patcher, accounts: accounts, proxy: proxy, stats: stats, initialTab: .stats, showLog: false),
            size: CGSize(width: 820, height: 1345),
            to: outURL.appendingPathComponent("stats.png")
        )

        try renderView(
            ContentView(patcher: patcher, accounts: accounts, proxy: proxy, stats: stats, initialTab: .patcher, showLog: true),
            size: CGSize(width: 820, height: 675),
            to: outURL.appendingPathComponent("patcher.png")
        )

        // Menu Bar Popover rendered inside a clean macOS dark popover card
        let menuCard = ZStack {
            LinearGradient(
                colors: [
                    Color(red: 0.10, green: 0.11, blue: 0.18),
                    Color(red: 0.06, green: 0.07, blue: 0.11)
                ],
                startPoint: .topLeading,
                endPoint: .bottomTrailing
            )
            MenuBarView(accounts: accounts, proxy: proxy, launchAtLoginOverride: true)
                .background(
                    RoundedRectangle(cornerRadius: 16, style: .continuous)
                        .fill(Color(nsColor: NSColor(calibratedRed: 0.12, green: 0.12, blue: 0.14, alpha: 1.0)))
                        .overlay(
                            RoundedRectangle(cornerRadius: 16, style: .continuous)
                                .stroke(Color.white.opacity(0.14), lineWidth: 1)
                        )
                        .shadow(color: .black.opacity(0.45), radius: 22, y: 10)
                )
                .padding(24)
        }

        try renderView(
            menuCard,
            size: CGSize(width: 364, height: 454),
            to: outURL.appendingPathComponent("menubar.png")
        )

        print("Rendered 5 screenshots to \(outURL.path)")
    }

    private static func renderView<V: View>(_ view: V, size: CGSize, to fileURL: URL) throws {
        let dark = NSAppearance(named: .darkAqua)
        NSApp.appearance = dark

        let root = view
            .frame(width: size.width, height: size.height)
            .environment(\.colorScheme, .dark)
            .environment(\.locale, Locale(identifier: "en_US"))
            .environment(\.controlActiveState, .key)

        let hosting = NSHostingView(rootView: root)
        hosting.appearance = dark
        hosting.frame = CGRect(origin: .zero, size: size)

        let window = KeyRenderWindow(
            contentRect: CGRect(origin: CGPoint(x: 40, y: 40), size: size),
            styleMask: [.borderless],
            backing: .buffered,
            defer: false
        )
        defer { window.orderOut(nil) }
        window.appearance = dark
        window.backgroundColor = NSColor(calibratedRed: 0.11, green: 0.11, blue: 0.13, alpha: 1.0)
        window.contentView = hosting
        NSApp.activate(ignoringOtherApps: true)
        window.makeKeyAndOrderFront(nil)

        hosting.layoutSubtreeIfNeeded()
        RunLoop.main.run(until: Date().addingTimeInterval(0.25))
        hosting.layoutSubtreeIfNeeded()
        hosting.displayIfNeeded()
        print("Render \(fileURL.lastPathComponent): appActive=\(NSApp.isActive) key=\(window.isKeyWindow)")

        let scale: CGFloat = 2.0
        let pixelW = Int(size.width * scale)
        let pixelH = Int(size.height * scale)

        guard let rep = NSBitmapImageRep(
            bitmapDataPlanes: nil,
            pixelsWide: pixelW,
            pixelsHigh: pixelH,
            bitsPerSample: 8,
            samplesPerPixel: 4,
            hasAlpha: true,
            isPlanar: false,
            colorSpaceName: .deviceRGB,
            bytesPerRow: 0,
            bitsPerPixel: 0
        ) else {
            throw NSError(domain: "Screenshots", code: 1, userInfo: [NSLocalizedDescriptionKey: "Bitmap allocation failed for \(fileURL.path)"])
        }
        rep.size = size
        hosting.cacheDisplay(in: hosting.bounds, to: rep)

        guard let png = rep.representation(using: .png, properties: [:]) else {
            throw NSError(domain: "Screenshots", code: 2, userInfo: [NSLocalizedDescriptionKey: "PNG encoding failed for \(fileURL.path)"])
        }
        try png.write(to: fileURL, options: .atomic)
    }

    private static func makeDemoEngines() throws -> (PatcherEngine, AccountsEngine, ProxyEngine, StatsEngine, URL) {
        let iso = ISO8601DateFormatter()
        let now = Date()
        let in3h = iso.string(from: now.addingTimeInterval(3 * 3600 + 25 * 60))
        let in4d = iso.string(from: now.addingTimeInterval(4 * 86400 + 6 * 3600))
        let in4h = iso.string(from: now.addingTimeInterval(4 * 3600 + 50 * 60))
        let in6d = iso.string(from: now.addingTimeInterval(6 * 86400 + 12 * 3600))

        let demoDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("open-agmanager-demo-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: demoDir, withIntermediateDirectories: true)

        let patcher = PatcherEngine(autoScan: false)
        patcher.logs = [
            LogEntry(timestamp: now.addingTimeInterval(-140), level: .info, message: "Open AGManager v2.2 (Native Swift) ready."),
            LogEntry(timestamp: now.addingTimeInterval(-95), level: .success, message: "Antigravity CLI (agy): Patched (cli_v2 @ 0x1a4c20) · Write-locked (uchg)"),
            LogEntry(timestamp: now.addingTimeInterval(-60), level: .success, message: "Local Proxy listening on http://127.0.0.1:8317 (Anthropic /v1/messages + OpenAI /v1/chat/completions)"),
            LogEntry(timestamp: now.addingTimeInterval(-12), level: .success, message: "Configured Claude Code, OpenCode & Pi → http://127.0.0.1:8317 (19 models)")
        ]

        var agyState = TargetState(kind: .agy)
        agyState.path = "/opt/homebrew/bin/agy"
        agyState.version = "2.2.14"
        agyState.fileSize = 68_420_000
        agyState.hasBackup = true
        agyState.isWriteLocked = true
        agyState.status = .patched(details: "cli_v2 @ 0x1a4c20 · ad-hoc signed")
        agyState.scanDurationMs = 19

        var ideState = TargetState(kind: .ide)
        ideState.path = "/Applications/Antigravity IDE.app/Contents/Resources/app/out/main.js"
        ideState.version = "1.18.3"
        ideState.fileSize = 4_920_000
        ideState.hasBackup = true
        ideState.isWriteLocked = false
        ideState.status = .patched(details: "isGoogleInternal bypassed (2 matches)")
        ideState.scanDurationMs = 7

        var mgrState = TargetState(kind: .manager)
        mgrState.path = nil
        mgrState.status = .notFound
        mgrState.scanDurationMs = 2

        patcher.states = [
            .agy: agyState,
            .ide: ideState,
            .manager: mgrState
        ]

        // Sanitized demo accounts
        let sampleModelsFull: [ModelQuota] = [
            ModelQuota(name: "gemini-4-neon-high", displayName: "Gemini 4 Neon", percentage: 86, resetTime: in3h),
            ModelQuota(name: "gemini-4-carbon-high", displayName: "Gemini 4 Carbon", percentage: 92, resetTime: in3h),
            ModelQuota(name: "gemini-4-hydrogen-high", displayName: "Gemini 4 Hydrogen", percentage: 100, resetTime: in3h),
            ModelQuota(name: "claude-opus-5-5-high", displayName: "Claude Opus 5.5", percentage: 94, resetTime: in3h),
            ModelQuota(name: "claude-sonnet-5-5-high", displayName: "Claude Sonnet 5.5", percentage: 94, resetTime: in3h)
        ]

        let acc1 = ManagedAccount(
            id: "demo-1",
            email: "alex.dev@gmail.com",
            name: "Alex Dev",
            token: OAuthTokenData(accessToken: "demo-access-1", refreshToken: "demo-refresh-active", expiryTimestamp: Int64(now.timeIntervalSince1970) + 3600),
            quota: AccountQuota(
                models: sampleModelsFull,
                quotaGroups: [
                    QuotaGroup(displayName: "Gemini", buckets: [
                        QuotaBucket(bucketId: "g-5h", window: "5h", remainingFraction: 0.86, resetTime: in3h),
                        QuotaBucket(bucketId: "g-7d", window: "7d", remainingFraction: 0.74, resetTime: in4d)
                    ]),
                    QuotaGroup(displayName: "Claude", buckets: [
                        QuotaBucket(bucketId: "c-5h", window: "5h", remainingFraction: 0.94, resetTime: in3h),
                        QuotaBucket(bucketId: "c-7d", window: "7d", remainingFraction: 0.88, resetTime: in4d)
                    ])
                ],
                subscriptionTier: "g1-pro-tier",
                tierDisplayName: "Google AI Pro",
                isTrial: false,
                lastUpdated: Int64(now.timeIntervalSince1970) - 90
            )
        )

        let acc2 = ManagedAccount(
            id: "demo-2",
            email: "studio.ultra@gmail.com",
            name: "Studio Ultra",
            token: OAuthTokenData(accessToken: "demo-access-2", refreshToken: "demo-refresh-2", expiryTimestamp: Int64(now.timeIntervalSince1970) + 3600),
            quota: AccountQuota(
                models: [
                    ModelQuota(name: "gemini-4-neon-high", displayName: "Gemini 4 Neon", percentage: 100, resetTime: in4h),
                    ModelQuota(name: "claude-opus-5-5-high", displayName: "Claude Opus 5.5", percentage: 100, resetTime: in4h),
                    ModelQuota(name: "claude-sonnet-5-5-high", displayName: "Claude Sonnet 5.5", percentage: 100, resetTime: in4h)
                ],
                quotaGroups: [
                    QuotaGroup(displayName: "Gemini", buckets: [
                        QuotaBucket(bucketId: "g-5h", window: "5h", remainingFraction: 1.0, resetTime: in4h),
                        QuotaBucket(bucketId: "g-7d", window: "7d", remainingFraction: 0.96, resetTime: in6d)
                    ]),
                    QuotaGroup(displayName: "Claude", buckets: [
                        QuotaBucket(bucketId: "c-5h", window: "5h", remainingFraction: 1.0, resetTime: in4h),
                        QuotaBucket(bucketId: "c-7d", window: "7d", remainingFraction: 0.98, resetTime: in6d)
                    ])
                ],
                subscriptionTier: "g1-ultra-tier",
                tierDisplayName: "Google AI Ultra",
                isTrial: false,
                lastUpdated: Int64(now.timeIntervalSince1970) - 90
            )
        )

        let acc3 = ManagedAccount(
            id: "demo-3",
            email: "sandbox.trial@gmail.com",
            name: "Sandbox Trial",
            token: OAuthTokenData(accessToken: "demo-access-3", refreshToken: "demo-refresh-3", expiryTimestamp: Int64(now.timeIntervalSince1970) + 3600),
            quota: AccountQuota(
                models: [
                    ModelQuota(name: "gemini-4-neon-high", displayName: "Gemini 4 Neon", percentage: 42, resetTime: in3h),
                    ModelQuota(name: "claude-sonnet-5-5-high", displayName: "Claude Sonnet 5.5", percentage: 18, resetTime: in3h)
                ],
                quotaGroups: [
                    QuotaGroup(displayName: "Gemini", buckets: [
                        QuotaBucket(bucketId: "g-5h", window: "5h", remainingFraction: 0.42, resetTime: in3h),
                        QuotaBucket(bucketId: "g-7d", window: "7d", remainingFraction: 0.65, resetTime: in4d)
                    ]),
                    QuotaGroup(displayName: "Claude", buckets: [
                        QuotaBucket(bucketId: "c-5h", window: "5h", remainingFraction: 0.18, resetTime: in3h),
                        QuotaBucket(bucketId: "c-7d", window: "7d", remainingFraction: 0.51, resetTime: in4d)
                    ])
                ],
                subscriptionTier: "g1-pro-tier",
                tierDisplayName: "Google AI Pro (Trial)",
                isTrial: true,
                lastUpdated: Int64(now.timeIntervalSince1970) - 90
            )
        )

        let acc4 = ManagedAccount(
            id: "demo-4",
            email: "backup.verify@gmail.com",
            name: "Backup Account",
            token: OAuthTokenData(accessToken: "demo-access-4", refreshToken: "demo-refresh-4", expiryTimestamp: Int64(now.timeIntervalSince1970) + 3600),
            quota: AccountQuota(
                models: [],
                quotaGroups: [],
                subscriptionTier: "g1-pro-tier",
                tierDisplayName: "Google AI Pro",
                isTrial: true,
                validationRequired: true,
                validationURL: "https://accounts.google.com/verify",
                validationMessage: "Verify your Google account to restore quota access.",
                lastUpdated: Int64(now.timeIntervalSince1970) - 90
            )
        )

        let accounts = AccountsEngine(
            store: AccountStore(fileURL: demoDir.appendingPathComponent("accounts.json")),
            autoLoad: false,
            logSink: { _, _ in }
        )
        accounts.accounts = ManagedAccount.sortedForDisplay([acc1, acc2, acc3, acc4])
        accounts.activeCLIRefreshToken = "demo-refresh-active"

        let proxy = ProxyEngine(
            store: ProxyConfigStore(fileURL: demoDir.appendingPathComponent("proxy.json")),
            codexStore: CodexAuthStore(fileURL: demoDir.appendingPathComponent("codex.json")),
            codexVaultStore: CodexVaultStore(fileURL: demoDir.appendingPathComponent("vault.json")),
            autoLoad: false,
            logSink: { _, _ in },
            onAccountTokenRefreshed: { _ in }
        )
        proxy.config = ProxyConfig(
            port: 8317,
            apiKey: "sk-openag-local",
            requireAuth: false,
            defaultTargetId: ProxyConfig.antigravityTargetId,
            defaultAntigravityModel: "claude-sonnet-5-5-high",
            defaultCodexModel: "gpt-6.2-sol",
            antigravityEnabled: true,
            codexEnabled: true,
            providers: [
                CustomAPIProvider(
                    id: "demo-deepseek",
                    name: "DeepSeek",
                    protocolKind: .openai,
                    baseURL: "https://api.deepseek.com",
                    apiKey: "sk-demo-deepseek-key",
                    defaultModel: "deepseek-v4-pro",
                    enabled: true
                ),
                CustomAPIProvider(
                    id: "demo-openrouter",
                    name: "OpenRouter",
                    protocolKind: .openai,
                    baseURL: "https://openrouter.ai/api",
                    apiKey: "sk-or-demo-key",
                    defaultModel: "anthropic/claude-sonnet-4",
                    models: ["anthropic/claude-sonnet-4", "openai/o3-mini", "meta-llama/llama-4-maverick"],
                    enabled: true
                )
            ],
            modelRoutes: []
        )
        proxy.isRunning = true
        proxy.activePort = 8317
        proxy.totalRequests = 148
        proxy.isClaudeCodeLinked = false
        proxy.isOpenCodeLinked = true
        proxy.isPiLinked = true
        let demoCodexAuth = CodexAuthData(
            accessToken: "demo-codex-token",
            refreshToken: "demo-codex-rt",
            expiresAt: Int64(now.timeIntervalSince1970) + 86400,
            accountId: "acct_demo",
            email: "alex.dev@gmail.com"
        )
        proxy.codexAuth = demoCodexAuth
        proxy.codexAccounts = [
            CodexAccount(
                id: "acct_demo",
                auth: demoCodexAuth,
                quota: CodexQuotaSnapshot(planType: "plus", primaryUsedPercent: 18, secondaryUsedPercent: 12)
            )
        ]
        proxy.activeCodexAccountId = "acct_demo"
        proxy.syncAccounts(accounts.accounts)
        proxy.recentLogs = [
            ProxyRequestLog(
                timestamp: now.addingTimeInterval(-8),
                method: "POST",
                path: "/v1/messages",
                requestedModel: "gpt-6.2-sol",
                resolvedModel: "gpt-6.2-sol",
                routeLabel: "Native Codex (ChatGPT)",
                statusCode: 200,
                durationMs: 1420,
                ttftMs: 380,
                inputTokens: 1240,
                outputTokens: 318
            ),
            ProxyRequestLog(
                timestamp: now.addingTimeInterval(-26),
                method: "POST",
                path: "/v1/messages",
                requestedModel: "gemini-4-neon-high",
                resolvedModel: "gemini-4-neon-high",
                routeLabel: "Antigravity Pool · studio.ultra@gmail.com",
                statusCode: 200,
                durationMs: 1185,
                ttftMs: 295,
                inputTokens: 2850,
                outputTokens: 412
            ),
            ProxyRequestLog(
                timestamp: now.addingTimeInterval(-49),
                method: "POST",
                path: "/v1/chat/completions",
                requestedModel: "deepseek-v4-pro",
                resolvedModel: "deepseek-v4-pro",
                routeLabel: "DeepSeek",
                statusCode: 200,
                durationMs: 1840,
                ttftMs: 510,
                inputTokens: 960,
                outputTokens: 540
            ),
            ProxyRequestLog(
                timestamp: now.addingTimeInterval(-82),
                method: "POST",
                path: "/v1/messages",
                requestedModel: "claude-opus-5-5-high",
                resolvedModel: "claude-opus-5-5-high",
                routeLabel: "Antigravity Pool · alex.dev@gmail.com",
                statusCode: 200,
                durationMs: 1650,
                ttftMs: 420,
                inputTokens: 3120,
                outputTokens: 286
            )
        ]

        let stats = StatsEngine(
            store: UsageStatsStore(fileURL: demoDir.appendingPathComponent("usage_stats.json")),
            autoLoad: false
        )
        let cal = Calendar.current
        let demoRef = cal.date(bySettingHour: 22, minute: 30, second: 0, of: now) ?? now
        stats.setDemoEvents(makeDemoUsageEvents(now: demoRef), range: .week7d, referenceDate: demoRef)

        return (patcher, accounts, proxy, stats, demoDir)
    }

    private static func makeDemoUsageEvents(now: Date) -> [UsageEvent] {
        let cal = Calendar.current
        let todayStart = cal.startOfDay(for: now)
        let dailyCounts = [28, 42, 35, 58, 51, 39, 64]
        // Weighted daytime/evening coding hours (bell curve peaking 14:00-17:00 & 20:00-21:00)
        let activeHours = [9, 10, 10, 11, 11, 11, 12, 12, 13, 14, 14, 14, 15, 15, 15, 15, 16, 16, 16, 17, 17, 18, 19, 20, 20, 21, 21, 22]

        struct Template {
            let model: String
            let base: String
            let effort: String?
            let provider: String
            let account: String?
            let inBase: Int
            let outBase: Int
            let cacheRatio: Double
            let ttft: Int
            let tps: Double
        }

        let templates: [Template] = [
            Template(model: "gemini-4-neon-xhigh", base: "gemini-4-neon", effort: "xhigh", provider: "agy CLI", account: nil, inBase: 19_400, outBase: 2_350, cacheRatio: 0.78, ttft: 340, tps: 138),
            Template(model: "claude-opus-5-5-high", base: "claude-opus-5-5", effort: "high", provider: "Antigravity", account: "alex.dev@gmail.com", inBase: 18_600, outBase: 2_400, cacheRatio: 0.74, ttft: 390, tps: 118),
            Template(model: "gpt-6.2-sol (xhigh)", base: "gpt-6.2-sol", effort: "xhigh", provider: "Codex", account: "alex.dev@gmail.com", inBase: 12_800, outBase: 1_780, cacheRatio: 0.58, ttft: 440, tps: 94),
            Template(model: "claude-sonnet-5-5-medium", base: "claude-sonnet-5-5", effort: "medium", provider: "Antigravity", account: "studio.ultra@gmail.com", inBase: 9_400, outBase: 1_320, cacheRatio: 0.68, ttft: 280, tps: 134),
            Template(model: "deepseek-v4-pro", base: "deepseek-v4-pro", effort: "medium", provider: "DeepSeek", account: nil, inBase: 8_200, outBase: 1_640, cacheRatio: 0.45, ttft: 490, tps: 76),
            Template(model: "gemini-4-hydrogen-low", base: "gemini-4-hydrogen", effort: "low", provider: "Antigravity", account: "sandbox.trial@gmail.com", inBase: 5_400, outBase: 820, cacheRatio: 0.38, ttft: 220, tps: 168),
            Template(model: "gpt-6.2-astra (max)", base: "gpt-6.2-astra", effort: "max", provider: "Codex", account: "alex.dev@gmail.com", inBase: 16_100, outBase: 2_120, cacheRatio: 0.55, ttft: 510, tps: 86),
            Template(model: "anthropic/claude-sonnet-4", base: "anthropic/claude-sonnet-4", effort: "high", provider: "OpenRouter", account: nil, inBase: 7_600, outBase: 1_190, cacheRatio: 0.52, ttft: 360, tps: 108)
        ]

        var events: [UsageEvent] = []
        var seq = 0

        for dayOffset in 0..<7 {
            let daysAgo = 6 - dayOffset
            guard let dayDate = cal.date(byAdding: .day, value: -daysAgo, to: todayStart) else { continue }
            let count = dailyCounts[dayOffset]
            for i in 0..<count {
                seq += 1
                let tpl = templates[(seq * 5 + dayOffset * 3 + i) % templates.count]
                let hour = activeHours[(i * 7 + dayOffset * 3) % activeHours.count]
                let minute = (seq * 13) % 58
                let rawDate = cal.date(byAdding: .minute, value: hour * 60 + minute, to: dayDate) ?? dayDate
                let eventDate = min(rawDate, now.addingTimeInterval(-30))

                let wave = 0.72 + Double((seq * 17 + i * 11) % 56) / 100.0
                let inTok = Int(Double(tpl.inBase) * wave)
                let outTok = Int(Double(tpl.outBase) * wave)
                let cacheTok = Int(Double(inTok) * tpl.cacheRatio)
                let cacheWriteTok = inTok / 14
                let reasoningTok = tpl.effort == "low" ? outTok / 5 : Int(Double(outTok) * 0.42)
                let isErr = (seq % 47 == 0)
                let ttft = max(140, tpl.ttft + ((seq * 29) % 160) - 70)
                let jitterTps = max(35.0, tpl.tps * (0.9 + Double((seq * 13) % 21) / 100.0))
                let dur = max(ttft + 400, Int(Double(outTok) / jitterTps * 1000.0) + ttft)

                events.append(UsageEvent(
                    timestamp: Int64(eventDate.timeIntervalSince1970),
                    model: tpl.model,
                    baseModel: tpl.base,
                    effort: tpl.effort,
                    provider: tpl.provider,
                    account: tpl.account,
                    statusCode: isErr ? 429 : 200,
                    durationMs: dur,
                    ttftMs: isErr ? nil : ttft,
                    inputTokens: isErr ? 0 : inTok,
                    outputTokens: isErr ? 0 : outTok,
                    cacheReadTokens: isErr ? 0 : cacheTok,
                    cacheWriteTokens: isErr ? 0 : cacheWriteTok,
                    reasoningTokens: isErr ? 0 : reasoningTok,
                    endpoint: tpl.provider == "agy CLI" ? "agy-cli" : ((seq % 5 == 0) ? "openai" : "anthropic"),
                    isStream: true,
                    error: isErr ? "Upstream HTTP 429" : nil
                ))
            }
        }
        return events
    }
}
