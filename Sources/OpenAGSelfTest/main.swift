import Foundation
import OpenAGCore

struct TestFailure: Error, CustomStringConvertible {
    let description: String
}

func check(_ cond: @autoclosure () -> Bool, _ msg: String, file: String = #fileID, line: Int = #line) throws {
    if !cond() {
        throw TestFailure(description: "Assertion failed at \(file):\(line) — \(msg)")
    }
}

func runTest(_ name: String, _ block: @Sendable () async throws -> Void) async -> Bool {
    do {
        try await block()
        print("  [PASS] \(name)")
        return true
    } catch {
        print("  [FAIL] \(name): \(error)")
        return false
    }
}

/// Requests are sequential. Require a completed successful server log for each response,
/// not just an echoed model name or a configured default route.
private final class LiveChecks: @unchecked Sendable {
    private let lock = NSLock()
    private var logs: [ProxyRequestLog] = []
    private var persistenceFailed = false
    private let config: ProxyConfig
    private let emails: Set<String>

    init(server: LocalProxyServer, config: ProxyConfig, accounts: [ManagedAccount], serving: Bool = false) {
        self.config = config
        emails = Set(accounts.map(\.email))
        server.onRequestLog = { [self] entry in
            if serving {
                print(terminalSafe("PROXY_LOG: \(entry.method) \(entry.path) model=\(entry.requestedModel) -> \(entry.routeLabel) status=\(entry.statusCode) ms=\(entry.durationMs) ttft=\(entry.ttftMs ?? -1)"))
            } else { lock.withLock { logs.append(entry) } }
        }
        server.onAccountTokenRefreshedWithExpected = { [self] account, original, rejected in
            do {
                let result = try AccountStore().updateTokenChecked(accountId: account.id, email: account.email, token: account.token,
                                                                    expectedRefreshToken: original,
                                                                    expectedAccessToken: account.token.refreshToken == original ? rejected : nil)
                guard result.committedTokenIDs.contains(account.id) else { throw POSIXError(.ESTALE) }
            } catch {
                lock.withLock { persistenceFailed = true }
                print("SAVE_ERR: refreshed credential was not committed")
            }
        }
    }

    func checkPersistence() throws {
        try check(!lock.withLock { persistenceFailed }, "Credential persistence failed")
    }

    func verify(model: String, streaming: Bool) async throws {
        let route = config.resolveRoute(for: model)
        try check(route.mappedModel == model, "Unexpected model remapping for \(model)")
        let deadline = DispatchTime.now() + 2
        while DispatchTime.now() < deadline {
            try checkPersistence()
            if let entry = lock.withLock({ logs.first(where: { $0.requestedModel == model && $0.statusCode == 200 }) }) {
                lock.withLock { logs.removeAll() }
                try check(entry.error == nil && entry.isStream == streaming, "Incomplete response for \(model)")
                try check(entry.resolvedModel == model, "Unexpected upstream model for \(model)")
                let valid: Bool
                if model.hasPrefix("gemini-") {
                    valid = route.targetId == ProxyConfig.antigravityTargetId && emails.contains(entry.routeLabel)
                } else if model.hasPrefix("gpt-") {
                    valid = route.targetId == ProxyConfig.codexTargetId && entry.routeLabel.hasPrefix("Codex (")
                } else {
                    let family = model.hasPrefix("deepseek-") ? "deepseek" : "skd"
                    let providers = config.providers.filter { provider in
                        let host = URL(string: provider.baseURL)?.host?.lowercased() ?? ""
                        return provider.enabled && (provider.name.lowercased().contains(family) || host.contains(family))
                    }
                    valid = providers.count == 1 && providers.first?.id == route.targetId && providers.first?.name == entry.routeLabel
                }
                try check(valid, "Unexpected provider for \(model): \(terminalSafe(entry.routeLabel))")
                return
            }
            try await Task.sleep(for: .milliseconds(20))
        }
        throw TestFailure(description: "No successful provider completion for \(model)")
    }
}

@main
struct SelfTestRunner {
    static func main() async {
        let args = Array(CommandLine.arguments.dropFirst())
        if let command = args.first {
            do {
                switch command {
                case "--live" where args.count == 1: try await runLiveCheck()
                case "--live-proxy" where args.count == 1: try await runLiveProxyCheck()
                case "--live-switch" where args.dropFirst().allSatisfy({ $0.hasPrefix("--exclude-email=") }):
                    try await runLiveMidChatSwitchTest()
                case "--serve-proxy" where args.count >= 2 && args.dropFirst(2).allSatisfy({ $0 == "--allow-unauthenticated" || $0.hasPrefix("--exclude-email=") }):
                    guard let port = UInt16(args[1]), port > 0 else { throw TestFailure(description: "Expected port 1...65535") }
                    try await runServeProxy(port: Int(port), allowUnauthenticated: args.contains("--allow-unauthenticated"))
                case "--sync-clients" where args.count == 1: try runSyncClients()
                default: throw TestFailure(description: "Invalid arguments; --serve-proxy requires PORT [--allow-unauthenticated] [--exclude-email=EMAIL]")
                }
            } catch { print("FAIL: \(terminalSafe(String(describing: error)))"); exit(1) }
            return
        }
        print("=== OpenAGCore Independent Test Suite ===")
        var passed = 0
        var failed = 0

        let tests: [(String, @Sendable () async throws -> Void)] = [
            ("CLI arm64 w2 gate (unpatched -> patch -> patched)", {
                var bytes = [UInt8](repeating: 0x00, count: 64)
                let seq: [UInt8] = [
                    0x81, 0x15, 0x00, 0xB5,
                    0x80, 0x0C, 0x00, 0xB4,
                    0x02, 0x20, 0x40, 0x39,
                    0x42, 0x0C, 0x00, 0x37,
                    0x58, 0x23, 0xFF, 0x97
                ]
                bytes.replaceSubrange(16..<(16 + seq.count), with: seq)
                var data = Data(bytes)
                let r1 = Gates.cliArm64W2.evaluate(in: data)
                try check(r1?.kind == .unpatched([24]), "Expected unpatched @ 24, got \(String(describing: r1))")
                data.replaceSubrange(24..<28, with: Gates.cliArm64W2.fixBytes)
                let r2 = Gates.cliArm64W2.evaluate(in: data)
                try check(r2?.kind == .patched([24]), "Expected patched @ 24, got \(String(describing: r2))")
            }),

            ("CLI arm64 w4 gate (unpatched -> patch -> patched)", {
                var bytes = [UInt8](repeating: 0xCC, count: 48)
                let seq: [UInt8] = [
                    0x40, 0x01, 0x00, 0xB4,
                    0x04, 0x20, 0x40, 0x39,
                    0x44, 0x01, 0x00, 0x37,
                    0x04, 0x94, 0x44, 0xA9
                ]
                bytes.replaceSubrange(8..<(8 + seq.count), with: seq)
                var data = Data(bytes)
                try check(Gates.cliArm64W4.evaluate(in: data)?.kind == .unpatched([12]), "Expected unpatched @ 12")
                data.replaceSubrange(12..<16, with: Gates.cliArm64W4.fixBytes)
                try check(Gates.cliArm64W4.evaluate(in: data)?.kind == .patched([12]), "Expected patched @ 12")
            }),

            ("Manager arm64 gate & uniqueness enforcement", {
                var bytes = [UInt8](repeating: 0x11, count: 64)
                let seq: [UInt8] = [
                    0x03, 0x20, 0x40, 0x39,
                    0x23, 0x01, 0x00, 0x36,
                    0xAA, 0xBB, 0xCC, 0xDD,
                    0x03, 0x10, 0x06, 0xA9
                ]
                bytes.replaceSubrange(12..<(12 + seq.count), with: seq)
                try check(Gates.managerArm64.evaluate(in: Data(bytes))?.kind == .unpatched([12]), "Expected unique match @ 12")
                bytes.replaceSubrange(36..<(36 + seq.count), with: seq)
                try check(Gates.managerArm64.evaluate(in: Data(bytes)) == nil, "Duplicate match must be rejected")
            }),

            ("go-keyring-base64 encode/decode & payload format", {
                let token = OAuthTokenData(
                    accessToken: "ya29.test-access",
                    refreshToken: "1//test-refresh",
                    expiresIn: 3600,
                    expiryTimestamp: 1_800_000_000,
                    tokenType: "Bearer",
                    idToken: "eyJ.test.id"
                )
                let json = try CLICredentialStore.buildKeyringJSONPayload(token: token)
                try check(json.contains("\"auth_method\":\"consumer\""), "auth_method missing")
                let encoded = CLICredentialStore.encodeGoKeyringValue(json)
                try check(encoded.hasPrefix("go-keyring-base64:"), "prefix missing")
                let decoded = try CLICredentialStore.decodeGoKeyringValue(encoded)
                try check(decoded == json, "roundtrip mismatch")
                let snap = try CLICredentialStore.parseCredentialPayload(decoded)
                try check(snap.refreshToken == "1//test-refresh", "refreshToken mismatch")
                try check(snap.accessToken == "ya29.test-access", "accessToken mismatch")
            }),

            ("CLICredentialStore local file sync in isolated temp dir", {
                let tmpHome = FileManager.default.temporaryDirectory
                    .appendingPathComponent("open-ag-test-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: tmpHome) }

                let acc = ManagedAccount(
                    email: "tester@example.com",
                    name: "Tester",
                    token: OAuthTokenData(accessToken: "ya29.local", refreshToken: "1//local-rt", expiryTimestamp: 1_800_000_000)
                )
                try CLICredentialStore.syncLocalFiles(account: acc, homeDirectory: tmpHome)
                let rb = CLICredentialStore.readLocalFileCredentials(homeDirectory: tmpHome)
                try check(rb?.refreshToken == "1//local-rt", "readback refreshToken mismatch")
                let ga = try String(contentsOf: tmpHome.appendingPathComponent(".gemini/google_accounts.json"), encoding: .utf8)
                try check(ga.contains("tester@example.com"), "google_accounts.json missing email")
            }),

            ("AccountStore CRUD & Antigravity Tools import dedup", {
                let tmpDir = FileManager.default.temporaryDirectory
                    .appendingPathComponent("open-ag-store-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: tmpDir) }
                try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)

                let store = AccountStore(fileURL: tmpDir.appendingPathComponent("accounts.json"))
                let toolsDir = tmpDir.appendingPathComponent("tools", isDirectory: true)
                try FileManager.default.createDirectory(at: toolsDir, withIntermediateDirectories: true)

                let older = """
                {"id":"old","email":"User@Gmail.com","last_used":1000,"token":{"access_token":"old","refresh_token":"1//old","expires_in":3600,"expiry_timestamp":1000}}
                """
                let newer = """
                {"id":"new","email":"user@gmail.com","last_used":2000,"token":{"access_token":"new","refresh_token":"1//new","expires_in":3600,"expiry_timestamp":2000},
                 "quota":{"subscription_tier":"g1-pro-tier","models":[{"name":"gemini-3-pro","percentage":88,"reset_time":"2026-12-05T00:00:00Z"}]}}
                """
                try older.write(to: toolsDir.appendingPathComponent("a.json"), atomically: true, encoding: .utf8)
                try newer.write(to: toolsDir.appendingPathComponent("b.json"), atomically: true, encoding: .utf8)

                let res = try store.importFromAntigravityTools(directory: toolsDir)
                try check(res.imported == 1 && res.total == 1, "dedup failed: \(res)")
                let loaded = store.load()
                try check(loaded.accounts[0].token.refreshToken == "1//new", "should pick newer token")
                try check(loaded.accounts[0].normalizedTier == "PRO", "tier should normalize to PRO")

                let afterDel = try store.delete(id: loaded.accounts[0].id)
                try check(afterDel.accounts.isEmpty, "delete failed")
            }),

            ("Google API response parsers (loadCodeAssist, models, quotaGroups)", {
                let lca = GoogleAPIClient.parseLoadCodeAssist(Data("""
                {"cloudaicompanionProject":{"id":"proj-123"},"paidTier":{"id":"g1-ultra-tier","name":"Google AI Ultra"}}
                """.utf8))
                try check(lca.projectId == "proj-123" && lca.subscriptionTier == "g1-ultra-tier" && !lca.isTrial, "loadCodeAssist paid parse failed")

                let lcaTrial = GoogleAPIClient.parseLoadCodeAssist(Data("""
                {"cloudaicompanionProject":"aicode-consumers","paidTier":{"id":"g1-pro-tier","name":"Google AI Pro · Trial"}}
                """.utf8))
                try check(lcaTrial.projectId == "aicode-consumers" && lcaTrial.subscriptionTier == "g1-pro-tier" && lcaTrial.isTrial && lcaTrial.tierDisplayName == "Google AI Pro · Trial", "loadCodeAssist trial parse failed")

                let models = GoogleAPIClient.parseFetchAvailableModels(Data("""
                {"models":{
                  "gemini-4-hydrogen":{"displayName":"Gemini 4 Hydrogen","quotaInfo":{"remainingFraction":0.75,"resetTime":"2026-12-05T10:00:00Z"}},
                  "internal-only":{"displayName":"Internal","quotaInfo":{"remainingFraction":1.0}}
                }}
                """.utf8))
                try check(models.count == 1 && models[0].percentage == 75, "models parse failed")

                let groups = GoogleAPIClient.parseQuotaSummary(Data("""
                {"groups":[{"displayName":"Gemini 4 Hydrogen","buckets":[{"bucketId":"h-5h","window":"5h","remainingFraction":0.62,"resetTime":"2026-12-05T00:00:00Z"}]}]}
                """.utf8))
                try check(groups.count == 1 && groups[0].buckets.first?.percentage == 62, "quotaGroups parse failed")
            }),

            ("Model filtering, variant collapsing & priority sort (Gemini 4 & Claude first)", {
                let payload = """
                {
                  "agentModelSorts": [{"displayName":"Recommended","groups":[{"modelIds":[
                    "gemini-4-neon-high","gemini-4-neon-low",
                    "gemini-4-hydrogen-high","gemini-4-hydrogen-low",
                    "gemini-4-carbon-disabled",
                    "claude-opus-5-5-high","claude-opus-5-5-low",
                    "claude-sonnet-5-5-disabled"
                  ]}]}],
                  "commandModelIds": ["gemini-3-flash"],
                  "groupedModels": {
                    "gemini-4-neon": {"displayName":"Gemini 4 Neon","supportedThinkingLevels":[{"thinkingSuffix":"high"},{"thinkingSuffix":"low"}]},
                    "gemini-4-hydrogen": {"displayName":"Gemini 4 Hydrogen","supportedThinkingLevels":[{"thinkingSuffix":"high"},{"thinkingSuffix":"low"}]},
                    "claude-opus-5-5": {"displayName":"Claude Opus 5.5","supportedThinkingLevels":[{"thinkingSuffix":"high"},{"thinkingSuffix":"low"}]}
                  },
                  "models": {
                    "gemini-4-neon-high": {"displayName":"Gemini 4 Neon (High)","quotaInfo":{"remainingFraction":0.95,"resetTime":"2026-12-05T10:00:00Z"}},
                    "gemini-4-neon-low": {"displayName":"Gemini 4 Neon (Low)","quotaInfo":{"remainingFraction":0.90,"resetTime":"2026-12-05T09:00:00Z"}},
                    "gemini-4-hydrogen-high": {"displayName":"Gemini 4 Hydrogen (High)","quotaInfo":{"remainingFraction":0.80,"resetTime":"2026-12-05T10:00:00Z"}},
                    "gemini-4-hydrogen-low": {"displayName":"Gemini 4 Hydrogen (Low)","quotaInfo":{"remainingFraction":0.80,"resetTime":"2026-12-05T10:00:00Z"}},
                    "gemini-4-carbon-disabled": {"displayName":"Gemini 4 Carbon"},
                    "claude-opus-5-5-high": {"displayName":"Claude Opus 5.5 (High)","quotaInfo":{"remainingFraction":1.0,"resetTime":"2026-12-05T11:00:00Z"}},
                    "claude-opus-5-5-low": {"displayName":"Claude Opus 5.5 (Low)","quotaInfo":{"remainingFraction":1.0,"resetTime":"2026-12-05T11:00:00Z"}},
                    "claude-sonnet-5-5-disabled": {"displayName":"Claude Sonnet 5.5"},
                    "gemini-3-flash": {"displayName":"Gemini 3 Flash","quotaInfo":{"remainingFraction":0.99,"resetTime":"2026-12-05T10:00:00Z"}},
                    "gemini-2.5-flash": {"displayName":"Gemini 3.5 Flash Lite","quotaInfo":{"remainingFraction":0.99,"resetTime":"2026-12-05T10:00:00Z"}},
                    "gemini-4-hydrogen-sonar": {"quotaInfo":{"remainingFraction":0.99}},
                    "tab_flash_lite_preview": {"quotaInfo":{"remainingFraction":1.0}}
                  }
                }
                """
                let parsed = GoogleAPIClient.parseFetchAvailableModels(Data(payload.utf8))
                let names = parsed.map(\.label)
                try check(names == ["Gemini 4 Neon", "Gemini 4 Hydrogen", "Claude Opus 5.5", "Gemini 3 Flash"], "Unexpected model list/order: \(names)")
                try check(parsed[0].percentage == 90, "Variant collapsing must pick min percentage, got \(parsed[0].percentage)")
                try check(parsed[0].resetTime == "2026-12-05T09:00:00Z", "Variant collapsing must pick earliest resetTime")
            }),

            ("Validation Required RPC parser & trusted Google URL check", {
                let rpc403 = """
                {
                  "error": {
                    "code": 403,
                    "message": "Verify your account to continue.",
                    "status": "PERMISSION_DENIED",
                    "details": [{
                      "@type": "type.googleapis.com/google.rpc.ErrorInfo",
                      "reason": "VALIDATION_REQUIRED",
                      "metadata": {
                        "validation_error_message": "Verify your account to continue.",
                        "validation_url": "https://accounts.google.com/v3/signin/continue?plt=abc123"
                      }
                    }]
                  }
                }
                """
                let v = GoogleAPIClient.parseValidationError(Data(rpc403.utf8))
                try check(v != nil, "Expected ValidationInfo")
                try check(v?.url == "https://accounts.google.com/v3/signin/continue?plt=abc123", "Unexpected URL: \(String(describing: v?.url))")
                try check(GoogleAPIClient.normalizeTrustedGoogleValidationURL("https://evil.example.com/phish") == nil, "Untrusted host must be rejected")
                try check(GoogleAPIClient.normalizeTrustedGoogleValidationURL("http://accounts.google.com/foo") == nil, "Non-HTTPS must be rejected")
            }),

            ("Account display sorting (non-trial Pro before Pro Trial before Free/errors)", {
                let tok = OAuthTokenData(accessToken: "a", refreshToken: "r")
                let aTrial = ManagedAccount(email: "a-trial@gmail.com", token: tok, quota: AccountQuota(subscriptionTier: "g1-pro-tier", tierDisplayName: "Google AI Pro · Trial", isTrial: true))
                let zPro = ManagedAccount(email: "z-pro@gmail.com", token: tok, quota: AccountQuota(subscriptionTier: "g1-pro-tier", tierDisplayName: "Google AI Pro", isTrial: false))
                let freeAcc = ManagedAccount(email: "b-free@gmail.com", token: tok, quota: AccountQuota(subscriptionTier: "free-tier"))
                let errPro = ManagedAccount(email: "c-err@gmail.com", token: tok, quota: AccountQuota(subscriptionTier: "g1-pro-tier", isTrial: false), lastError: "invalid_grant")
                let sorted = ManagedAccount.sortedForDisplay([errPro, freeAcc, aTrial, zPro])
                try check(sorted.map(\.email) == ["z-pro@gmail.com", "a-trial@gmail.com", "b-free@gmail.com", "c-err@gmail.com"], "Wrong sort order: \(sorted.map(\.email))")
                try check(zPro.tierBadgeText == "PRO" && aTrial.tierBadgeText == "PRO · TRIAL", "Wrong tier badges")
            }),

            ("OAuthLoopbackServer live HTTP callback round-trip", {
                let server = OAuthLoopbackServer()
                try server.start()
                defer { server.stop() }
                try check(server.port > 0, "ephemeral port not bound")

                let expectedState = server.state
                let port = server.port
                async let codeTask = server.waitForCode(timeoutSeconds: 5)
                try await Task.sleep(nanoseconds: 50_000_000)

                let url = URL(string: "http://127.0.0.1:\(port)/oauth-callback?code=live_code_42&state=\(expectedState)")!
                let (data, resp) = try await URLSession.shared.data(from: url)
                try check((resp as? HTTPURLResponse)?.statusCode == 200, "HTTP 200 expected")
                try check((String(data: data, encoding: .utf8) ?? "").contains("Signed in"), "HTML body missing")
                let code = try await codeTask
                try check(code == "live_code_42", "code mismatch: \(code)")
            }),

            ("Quota reset countdown & live relative-updated formatting", {
                let now = Date(timeIntervalSince1970: 1_700_000_000)
                let f = ISO8601DateFormatter()
                try check(QuotaFormatting.formatResetCountdown(f.string(from: now.addingTimeInterval(3 * 3600 + 15 * 60)), now: now) == "3h 15m", "3h 15m failed")
                try check(QuotaFormatting.formatResetCountdown(f.string(from: now.addingTimeInterval(2 * 86400 + 5 * 3600)), now: now) == "2d 5h", "2d 5h failed")
                try check(QuotaFormatting.formatResetCountdown(f.string(from: now.addingTimeInterval(-10)), now: now) == "Ready", "Ready failed")
                let ts = Int64(now.timeIntervalSince1970)
                try check(QuotaFormatting.formatRelativeUpdated(ts - 2, now: now) == "just now", "just now failed")
                try check(QuotaFormatting.formatRelativeUpdated(ts - 23, now: now) == "23s ago", "23s ago failed")
                try check(QuotaFormatting.formatRelativeUpdated(ts - 305, now: now) == "5m ago", "5m ago failed")
                try check(QuotaFormatting.formatRelativeUpdated(ts - 7400, now: now) == "2h ago", "2h ago failed")
                try check(QuotaFormatting.formatRelativeUpdated(ts - 200_000, now: now) == "2d ago", "2d ago failed")
            }),

            ("Dual quota buckets ordering (5h before 7d/weekly)", {
                let g = QuotaGroup(displayName: "Gemini Models", buckets: [
                    QuotaBucket(bucketId: "gemini-weekly", window: "weekly", remainingFraction: 0.99, resetTime: ""),
                    QuotaBucket(bucketId: "gemini-5h", window: "5h", remainingFraction: 0.72, resetTime: "")
                ])
                let ordered = g.orderedBuckets
                try check(ordered.count == 2, "Expected 2 buckets")
                try check(ordered[0].shortWindowLabel == "5h" && ordered[0].percentage == 72, "5h must be first")
                try check(ordered[1].shortWindowLabel == "7d" && ordered[1].percentage == 99, "7d must be second")
            }),

            ("Smart Account Rotation (tier + quota + depleted & verification filtering)", {
                let proFull = ManagedAccount(
                    email: "pro-full@gmail.com",
                    token: OAuthTokenData(accessToken: "a1", refreshToken: "rt-pro-full"),
                    quota: AccountQuota(
                        quotaGroups: [
                            QuotaGroup(displayName: "Gemini Models", buckets: [QuotaBucket(bucketId: "g-5h", window: "5h", remainingFraction: 0.95, resetTime: "")]),
                            QuotaGroup(displayName: "Claude and GPT models", buckets: [QuotaBucket(bucketId: "c-5h", window: "5h", remainingFraction: 0.99, resetTime: "")])
                        ],
                        subscriptionTier: "g1-pro-tier",
                        tierDisplayName: "Google AI Pro",
                        isTrial: false
                    )
                )
                let proLow = ManagedAccount(
                    email: "pro-low@gmail.com",
                    token: OAuthTokenData(accessToken: "a2", refreshToken: "rt-pro-low"),
                    quota: AccountQuota(
                        quotaGroups: [
                            QuotaGroup(displayName: "Gemini Models", buckets: [QuotaBucket(bucketId: "g-5h", window: "5h", remainingFraction: 0.02, resetTime: "")])
                        ],
                        subscriptionTier: "g1-pro-tier",
                        tierDisplayName: "Google AI Pro",
                        isTrial: false
                    )
                )
                let proZero = ManagedAccount(
                    email: "pro-zero@gmail.com",
                    token: OAuthTokenData(accessToken: "a5", refreshToken: "rt-pro-zero"),
                    quota: AccountQuota(
                        quotaGroups: [
                            QuotaGroup(displayName: "Gemini Models", buckets: [QuotaBucket(bucketId: "g-5h", window: "5h", remainingFraction: 0.0, resetTime: "")])
                        ],
                        subscriptionTier: "g1-pro-tier",
                        tierDisplayName: "Google AI Pro",
                        isTrial: false
                    )
                )
                let trialFull = ManagedAccount(
                    email: "trial-full@gmail.com",
                    token: OAuthTokenData(accessToken: "a3", refreshToken: "rt-trial"),
                    quota: AccountQuota(
                        quotaGroups: [
                            QuotaGroup(displayName: "Gemini Models", buckets: [QuotaBucket(bucketId: "g-5h", window: "5h", remainingFraction: 0.99, resetTime: "")])
                        ],
                        subscriptionTier: "g1-pro-tier",
                        tierDisplayName: "Google AI Pro · Trial",
                        isTrial: true
                    )
                )
                let freeFull = ManagedAccount(
                    email: "free-full@gmail.com",
                    token: OAuthTokenData(accessToken: "a6", refreshToken: "rt-free"),
                    quota: AccountQuota(
                        quotaGroups: [
                            QuotaGroup(displayName: "Gemini Models", buckets: [QuotaBucket(bucketId: "g-5h", window: "5h", remainingFraction: 1.0, resetTime: "")])
                        ],
                        subscriptionTier: "FREE",
                        isTrial: false
                    )
                )
                let needsVerif = ManagedAccount(
                    email: "verif@gmail.com",
                    token: OAuthTokenData(accessToken: "a4", refreshToken: "rt-verif"),
                    quota: AccountQuota(subscriptionTier: "g1-pro-tier", isTrial: false, validationRequired: true, validationURL: "https://accounts.google.com/v3/signin/continue")
                )

                // Paid Pro accounts with >0% (even 2%) strictly beat 99% Trial and 100% Free; only 0% Pro falls below them
                let all = [proZero, freeFull, proLow, needsVerif, trialFull, proFull]
                let ranked = AccountRotation.rankedHealthyAccounts(all)
                try check(
                    ranked.map(\.email) == ["pro-full@gmail.com", "pro-low@gmail.com", "trial-full@gmail.com", "free-full@gmail.com", "pro-zero@gmail.com"],
                    "Unexpected ranking: \(ranked.map(\.email))"
                )

                // Rotating away from 0% Pro picks full Pro
                let pick1 = AccountRotation.pickNextForRotation(accounts: all, currentRefreshToken: "rt-pro-zero")
                try check(pick1?.email == "pro-full@gmail.com", "Expected pro-full, got \(String(describing: pick1?.email))")

                // Rotating when on #1 Pro rotates to another usable paid Pro (pro-low 2%), NEVER jumping to Trial
                let pick2 = AccountRotation.pickNextForRotation(accounts: all, currentRefreshToken: "rt-pro-full")
                try check(pick2?.email == "pro-low@gmail.com", "Expected pro-low before trial, got \(String(describing: pick2?.email))")

                // When ALL paid Pro accounts are at 0%, Trial is finally selected over Free
                let onlyZeroPro = [proZero, freeFull, trialFull]
                let pick3 = AccountRotation.pickNextForRotation(accounts: onlyZeroPro, currentRefreshToken: "rt-pro-zero")
                try check(pick3?.email == "trial-full@gmail.com", "Expected trial-full once all Pro hit 0%, got \(String(describing: pick3?.email))")
            }),

            ("Proxy translators (Anthropic/OpenAI <-> Antigravity, schema sanitizer, SSE)", {
                try check(ProxyTranslators.resolveAntigravityModel("claude-sonnet-4-5") == "claude-sonnet-5-5-high", "sonnet alias failed")
                try check(ProxyTranslators.resolveAntigravityModel("claude-opus-4-6") == "claude-opus-5-5-high", "opus alias failed")
                try check(ProxyTranslators.resolveAntigravityModel("claude-haiku-4-5") == "gemini-3-flash", "haiku alias failed")
                try check(ProxyTranslators.resolveAntigravityModel("gemini-4-hydrogen-low") == "gemini-4-hydrogen-low", "explicit effort must be preserved")

                let anthropicReq: [String: Any] = [
                    "model": "claude-sonnet-5-5",
                    "system": [["type": "text", "text": "Be concise"]],
                    "max_tokens": 256,
                    "messages": [
                        ["role": "user", "content": "Check weather"],
                        ["role": "assistant", "content": [["type": "tool_use", "id": "tu_1", "name": "get_weather", "input": ["city": "NYC"]]]],
                        ["role": "user", "content": [["type": "tool_result", "tool_use_id": "tu_1", "content": "Sunny 22C"]]]
                    ],
                    "tools": [[
                        "name": "get_weather",
                        "description": "Get weather",
                        "input_schema": ["type": "object", "$schema": "http://json-schema.org/draft-07/schema#", "additionalProperties": false, "properties": ["city": ["type": ["string", "null"]]]]
                    ]]
                ]
                let env = ProxyTranslators.anthropicToAntigravity(body: anthropicReq, resolvedModel: "claude-sonnet-5-5-high", projectId: "proj-x")
                try check((env["project"] as? String) == "proj-x" && (env["model"] as? String) == "claude-sonnet-5-5-high", "envelope mismatch")
                let inner = env["request"] as? [String: Any]
                let tools = inner?["tools"] as? [[String: Any]]
                let decls = tools?.first?["functionDeclarations"] as? [[String: Any]]
                let params = decls?.first?["parameters"] as? [String: Any]
                try check(params?["$schema"] == nil && params?["additionalProperties"] == nil, "schema sanitizer missed unsupported keys")

                let agResp = Data("""
                {"response":{"responseId":"msg_1","candidates":[{"content":{"role":"model","parts":[{"thought":true,"text":"hmm"},{"text":"Hello!"},{"functionCall":{"id":"c1","name":"ping","args":{"x":1}}}]},"finishReason":"STOP"}],"usageMetadata":{"promptTokenCount":10,"candidatesTokenCount":5}}}
                """.utf8)
                let aOut = try JSONSerialization.jsonObject(with: ProxyTranslators.antigravityToAnthropicResponse(agResp, requestedModel: "claude-sonnet-5-5")) as? [String: Any]
                try check((aOut?["stop_reason"] as? String) == "tool_use", "Anthropic stop_reason should be tool_use")
                try check(((aOut?["content"] as? [[String: Any]])?.count ?? 0) == 3, "Expected thinking+text+tool_use blocks")

                let oOut = try JSONSerialization.jsonObject(with: ProxyTranslators.antigravityToOpenAIResponse(agResp, requestedModel: "gpt-test")) as? [String: Any]
                let choice = (oOut?["choices"] as? [[String: Any]])?.first
                try check((choice?["finish_reason"] as? String) == "tool_calls", "OpenAI finish_reason should be tool_calls")

                let aConv = ProxyTranslators.AnthropicSSEConverter(requestedModel: "claude-sonnet-5-5")
                let aEvents = aConv.processAntigravityChunk(agResp) + aConv.finish()
                try check(aEvents.contains(where: { $0.contains("event: message_start") }) && aEvents.contains(where: { $0.contains("event: message_stop") }), "Anthropic SSE sequence incomplete")

                let oConv = ProxyTranslators.OpenAISSEConverter(requestedModel: "gpt-test")
                let oEvents = oConv.processAntigravityChunk(agResp) + oConv.finish()
                try check(oEvents.last == "data: [DONE]\n\n", "OpenAI SSE must end with [DONE]")
            }),

            ("Proxy config store, routing & Claude Code client config in isolated temp dir", {
                let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("open-ag-proxy-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: tmp) }
                try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

                let ds = CustomAPIProvider(id: "ds", name: "DeepSeek", protocolKind: .openai, baseURL: "https://api.deepseek.com", apiKey: "sk-ds", defaultModel: "deepseek-chat")
                let cfg = ProxyConfig(port: 8317, providers: [ds], modelRoutes: [ModelRouteRule(pattern: "deepseek*", targetId: "ds", targetModel: "deepseek-reasoner")])
                let store = ProxyConfigStore(fileURL: tmp.appendingPathComponent("proxy_config.json"))
                try store.save(cfg)
                let loaded = store.load()
                try check(loaded == cfg, "ProxyConfig round-trip mismatch")
                let r1 = loaded.resolveRoute(for: "deepseek-v3")
                try check(r1.targetId == "ds" && r1.mappedModel == "deepseek-reasoner", "Route rule failed: \(r1)")
                let r2 = loaded.resolveRoute(for: "claude-sonnet-5-5")
                try check(r2.targetId == ProxyConfig.antigravityTargetId, "Default route should be antigravity")

                // Disabling Antigravity Pool excludes it from routing and catalog
                var disabledAG = loaded
                disabledAG.antigravityEnabled = false
                try check(!disabledAG.catalogModels().contains(where: { $0.id == "gemini-4-hydrogen" }), "Disabled AG pool should not advertise Gemini 4")
                let r3 = disabledAG.resolveRoute(for: "gemini-4-hydrogen")
                try check(r3.targetId != ProxyConfig.antigravityTargetId, "Disabled AG pool must not be routed to: \(r3)")

                // Claude Code settings apply + reset in isolated fake home (verifying modelPicker)
                let claudeDir = tmp.appendingPathComponent(".claude", isDirectory: true)
                try FileManager.default.createDirectory(at: claudeDir, withIntermediateDirectories: true)
                try Data("{\"theme\":\"dark\",\"env\":{\"CUSTOM_KEEP\":\"1\"}}".utf8).write(to: claudeDir.appendingPathComponent("settings.json"))
                let cat = loaded.catalogModels()
                try check(cat.contains(where: { $0.id == "deepseek-v4-pro" }) && cat.contains(where: { $0.id == "deepseek-flash" }), "DeepSeek provider should advertise deepseek-v4-pro and deepseek-flash")
                try check(!cat.contains(where: { $0.id == "deepseek-chat" || $0.id == "deepseek-reasoner" }), "Legacy DeepSeek aliases should not clutter catalog")
                try check(cat.contains(where: { $0.id == "gpt-6.2-astra" }), "Native Codex should advertise gpt-6.2-astra")
                try check(cat.filter({ $0.id.hasPrefix("gemini-4-neon") }).count == 1, "Catalog must not duplicate gemini-4-neon")
                try ClientConfigHelper.applyToClaudeCode(baseURL: "http://127.0.0.1:8317", apiKey: "sk-test", model: "claude-sonnet-5-5-high", models: cat, homeDirectory: tmp)
                try check(ClientConfigHelper.isClaudeCodeConfiguredForProxy(port: 8317, homeDirectory: tmp), "Claude Code should detect proxy")
                let applied = try JSONSerialization.jsonObject(with: Data(contentsOf: claudeDir.appendingPathComponent("settings.json"))) as? [String: Any]
                try check((applied?["theme"] as? String) == "dark", "Unrelated settings key must be preserved")
                try check(((applied?["env"] as? [String: Any])?["CUSTOM_KEEP"] as? String) == "1", "Unrelated env key must be preserved")
                let picker = applied?["modelPicker"] as? [String: Any]
                try check((picker?["replaceBuiltInOptions"] as? Bool) == true, "modelPicker.replaceBuiltInOptions must be true")
                try check(((picker?["options"] as? [[String: Any]])?.count ?? 0) == cat.count, "modelPicker.options count mismatch")
                try ClientConfigHelper.resetClaudeCodeToPro(homeDirectory: tmp)
                let afterReset = try JSONSerialization.jsonObject(with: Data(contentsOf: claudeDir.appendingPathComponent("settings.json"))) as? [String: Any]
                try check(afterReset?["modelPicker"] == nil, "modelPicker must be removed on reset")
                try check(!ClientConfigHelper.isClaudeCodeConfiguredForProxy(port: 8317, homeDirectory: tmp), "Claude Code reset failed")

                // OpenCode apply + reset in isolated fake home (verifying enabled_providers)
                let ocDir = tmp.appendingPathComponent(".config/opencode", isDirectory: true)
                try FileManager.default.createDirectory(at: ocDir, withIntermediateDirectories: true)
                try Data("{\"$schema\":\"https://opencode.ai/config.json\",\"theme\":\"nord\"}".utf8).write(to: ocDir.appendingPathComponent("opencode.json"))
                try ClientConfigHelper.applyToOpenCode(baseURL: "http://127.0.0.1:8317", apiKey: "sk-test", defaultModel: "deepseek-chat", models: cat, homeDirectory: tmp)
                try check(ClientConfigHelper.isOpenCodeConfiguredForProxy(port: 8317, homeDirectory: tmp), "OpenCode should detect proxy")
                let ocApplied = try JSONSerialization.jsonObject(with: Data(contentsOf: ocDir.appendingPathComponent("opencode.json"))) as? [String: Any]
                try check((ocApplied?["theme"] as? String) == "nord", "OpenCode unrelated key lost")
                try check((ocApplied?["model"] as? String) == "openag/deepseek-chat", "OpenCode model mismatch")
                try check((ocApplied?["enabled_providers"] as? [String]) == ["openag"], "OpenCode enabled_providers must isolate openag")
                try ClientConfigHelper.resetOpenCode(homeDirectory: tmp)
                try check(!ClientConfigHelper.isOpenCodeConfiguredForProxy(port: 8317, homeDirectory: tmp), "OpenCode reset failed")

                // Pi apply + reset in isolated fake home (verifying enabledModels)
                let piDir = tmp.appendingPathComponent(".pi/agent", isDirectory: true)
                try FileManager.default.createDirectory(at: piDir, withIntermediateDirectories: true)
                try Data("{\"lastChangelogVersion\":\"1.8.0\"}".utf8).write(to: piDir.appendingPathComponent("settings.json"))
                try ClientConfigHelper.applyToPi(baseURL: "http://127.0.0.1:8317", apiKey: "sk-test", defaultModel: "deepseek-chat", models: cat, homeDirectory: tmp)
                try check(ClientConfigHelper.isPiConfiguredForProxy(port: 8317, homeDirectory: tmp), "Pi should detect proxy")
                let piSettings = try JSONSerialization.jsonObject(with: Data(contentsOf: piDir.appendingPathComponent("settings.json"))) as? [String: Any]
                try check((piSettings?["lastChangelogVersion"] as? String) == "1.8.0", "Pi settings unrelated key lost")
                try check((piSettings?["defaultProvider"] as? String) == "openag" && (piSettings?["defaultModel"] as? String) == "deepseek-chat", "Pi default model mismatch")
                try check((piSettings?["enabledModels"] as? [String]) == ["openag/*"], "Pi enabledModels mismatch")
                try ClientConfigHelper.resetPi(homeDirectory: tmp)
                try check(!ClientConfigHelper.isPiConfiguredForProxy(port: 8317, homeDirectory: tmp), "Pi reset failed")

                // Mid-chat thinking sanitizer for Anthropic passthrough
                let dirtyHistory: [String: Any] = [
                    "messages": [
                        ["role": "user", "content": "hi"],
                        ["role": "assistant", "content": [
                            ["type": "thinking", "thinking": "from gemini without sig"],
                            ["type": "thinking", "thinking": "from claude with sig", "signature": "sig_valid_123"],
                            ["type": "text", "text": "hello"]
                        ]]
                    ]
                ]
                let cleaned = ProxyTranslators.sanitizeAnthropicHistoryForPassthrough(dirtyHistory)
                let cMsgs = (cleaned["messages"] as? [[String: Any]]) ?? []
                let aBlocks = (cMsgs[1]["content"] as? [[String: Any]]) ?? []
                try check(aBlocks.count == 2, "Unsigned thinking block must be stripped, keeping signed + text")
            }),

            ("Cross-protocol translators (Anthropic <-> OpenAI non-stream & SSE)", {
                let aReq: [String: Any] = [
                    "model": "deepseek-chat",
                    "system": "Be brief",
                    "max_tokens": 64,
                    "messages": [["role": "user", "content": "Hi"]]
                ]
                let oReq = ProxyTranslators.anthropicRequestToOpenAI(aReq, model: "deepseek-chat", stream: false)
                let oMsgs = (oReq["messages"] as? [[String: Any]]) ?? []
                try check(oMsgs.count == 2 && (oMsgs[0]["role"] as? String) == "system", "anthropic->openai messages mismatch")

                let oResp = Data("""
                {"id":"cmpl_1","choices":[{"message":{"role":"assistant","content":"Hello","reasoning_content":"think"},"finish_reason":"stop"}],"usage":{"prompt_tokens":5,"completion_tokens":2}}
                """.utf8)
                let aResp = try JSONSerialization.jsonObject(with: ProxyTranslators.openAIResponseToAnthropic(oResp, requestedModel: "deepseek-chat")) as? [String: Any]
                try check((aResp?["stop_reason"] as? String) == "end_turn", "openai->anthropic stop_reason mismatch")
                try check(((aResp?["content"] as? [[String: Any]])?.count ?? 0) == 2, "expected thinking+text blocks")

                let o2a = ProxyTranslators.OpenAIToAnthropicSSEConverter(requestedModel: "deepseek-chat")
                let oChunk = Data("{\"id\":\"c1\",\"choices\":[{\"delta\":{\"content\":\"Hi\"},\"finish_reason\":\"stop\"}]}".utf8)
                let aEvs = o2a.processOpenAIChunk(oChunk) + o2a.finish()
                try check(aEvs.contains(where: { $0.contains("text_delta") }) && aEvs.contains(where: { $0.contains("message_stop") }), "OpenAI->Anthropic SSE failed")

                let oIn: [String: Any] = ["model": "gpt-6.2-sol", "messages": [["role": "system", "content": "sys"], ["role": "user", "content": "ping"]]]
                let aOut = ProxyTranslators.openAIRequestToAnthropic(oIn, model: "gpt-6.2-sol", stream: false)
                try check((aOut["system"] as? String) == "sys", "openai->anthropic system mismatch")

                let aRespRaw = Data("""
                {"id":"msg_1","content":[{"type":"text","text":"pong"}],"stop_reason":"end_turn","usage":{"input_tokens":4,"output_tokens":1}}
                """.utf8)
                let oBack = try JSONSerialization.jsonObject(with: ProxyTranslators.anthropicResponseToOpenAI(aRespRaw, requestedModel: "gpt-6.2-sol")) as? [String: Any]
                let oMsg = ((oBack?["choices"] as? [[String: Any]])?.first?["message"] as? [String: Any])
                try check((oMsg?["content"] as? String) == "pong", "anthropic->openai content mismatch")

                let a2o = ProxyTranslators.AnthropicToOpenAISSEConverter(requestedModel: "gpt-6.2-sol")
                let aChunk = Data("{\"type\":\"content_block_delta\",\"delta\":{\"type\":\"text_delta\",\"text\":\"pong\"}}".utf8)
                let oEvs = a2o.processAnthropicChunk(aChunk) + a2o.finish()
                try check(oEvs.contains(where: { $0.contains("\"content\":\"pong\"") }) && oEvs.last == "data: [DONE]\n\n", "Anthropic->OpenAI SSE failed")
            }),

            ("Native Codex backend (auth parsers, Responses translators, SSE & non-stream aggregator)", {
                // Build a fake unsigned JWT with exp & email claims
                let hdr = Data("{\"alg\":\"none\"}".utf8).base64EncodedString().replacingOccurrences(of: "=", with: "")
                let pay = Data("{\"exp\":1899999999,\"https://api.openai.com/profile\":{\"email\":\"codex@test.dev\"},\"https://api.openai.com/auth\":{\"chatgpt_account_id\":\"acct_123\"}}".utf8)
                    .base64EncodedString()
                    .replacingOccurrences(of: "+", with: "-")
                    .replacingOccurrences(of: "/", with: "_")
                    .replacingOccurrences(of: "=", with: "")
                let fakeJWT = "\(hdr).\(pay).sig"

                let ccpData = Data("""
                {"access":"\(fakeJWT)","refresh":"rt_ccp","expires":1899999999000,"accountId":"acct_123"}
                """.utf8)
                let parsedCCP = CodexAuthStore.parseCCPAuthData(ccpData)
                try check(parsedCCP?.email == "codex@test.dev" && parsedCCP?.accountId == "acct_123" && parsedCCP?.expiresAt == 1899999999, "CCP auth parse failed")

                let cliData = Data("""
                {"tokens":{"access_token":"\(fakeJWT)","refresh_token":"rt_cli","account_id":"acct_123"}}
                """.utf8)
                let parsedCLI = CodexAuthStore.parseCodexCLIAuthData(cliData)
                try check(parsedCLI?.refreshToken == "rt_cli" && parsedCLI?.email == "codex@test.dev", "Codex CLI auth parse failed")

                try check(CodexTranslators.resolveCodexModel("gpt-6.2-sol[1m]") == "gpt-6.2-sol", "bracket strip failed")
                try check(CodexTranslators.resolveCodexModel("claude-sonnet-4-5", defaultModel: "gpt-6.2-sol") == "gpt-6.2-sol", "alias fallback failed")

                let aReq: [String: Any] = [
                    "model": "gpt-6.2-sol",
                    "system": "Be brief",
                    "messages": [
                        ["role": "user", "content": "Run tool"],
                        ["role": "assistant", "content": [["type": "tool_use", "id": "call_1", "name": "ls", "input": ["dir": "."]]]],
                        ["role": "user", "content": [["type": "tool_result", "tool_use_id": "call_1", "content": "file.txt"]]]
                    ],
                    "tools": [["name": "ls", "description": "list", "input_schema": ["type": "object", "properties": [String: Any]()]]]
                ]
                let codexPayload = CodexTranslators.anthropicToCodexResponses(aReq, resolvedModel: "gpt-6.2-sol")
                try check((codexPayload["store"] as? Bool) == false && (codexPayload["stream"] as? Bool) == true, "Codex store/stream flags wrong")
                try check((codexPayload["instructions"] as? String) == CodexTranslators.defaultInstructions, "instructions missing")
                let inputs = (codexPayload["input"] as? [[String: Any]]) ?? []
                let firstDevText = ((inputs.first?["content"] as? [[String: Any]])?.first?["text"] as? String) ?? ""
                try check((inputs.first?["role"] as? String) == "developer" && firstDevText == "Be brief", "developer system prompt missing")
                try check(inputs.contains(where: { ($0["type"] as? String) == "function_call" }), "function_call missing")
                try check(inputs.contains(where: { ($0["type"] as? String) == "function_call_output" }), "function_call_output missing")

                let sseEvents = [
                    Data("{\"type\":\"response.created\",\"response\":{\"id\":\"resp_1\"}}".utf8),
                    Data("{\"type\":\"response.reasoning_summary_text.delta\",\"delta\":\"thinking...\"}".utf8),
                    Data("{\"type\":\"response.output_text.delta\",\"delta\":\"Hello \"}".utf8),
                    Data("{\"type\":\"response.output_text.delta\",\"delta\":\"world\"}".utf8),
                    Data("{\"type\":\"response.completed\",\"response\":{\"usage\":{\"input_tokens\":12,\"output_tokens\":4}}}".utf8)
                ]
                let aConv = CodexTranslators.CodexToAnthropicSSEConverter(requestedModel: "gpt-6.2-sol")
                let aOut = sseEvents.flatMap { aConv.processEvent($0) } + aConv.finish()
                try check(aOut.contains(where: { $0.contains("thinking_delta") }) && aOut.contains(where: { $0.contains("text_delta") }) && aOut.contains(where: { $0.contains("message_stop") }), "Codex->Anthropic SSE failed")

                let oConv = CodexTranslators.CodexToOpenAISSEConverter(requestedModel: "gpt-6.2-sol")
                let oOut = sseEvents.flatMap { oConv.processEvent($0) } + oConv.finish()
                try check(oOut.contains(where: { $0.contains("reasoning_content") }) && oOut.last == "data: [DONE]\n\n", "Codex->OpenAI SSE failed")

                let agg = CodexTranslators.CodexResponseAggregator()
                for ev in sseEvents { agg.processEvent(ev) }
                let aggA = String(data: agg.buildAnthropicJSON(requestedModel: "gpt-6.2-sol"), encoding: .utf8) ?? ""
                let aggO = String(data: agg.buildOpenAIJSON(requestedModel: "gpt-6.2-sol"), encoding: .utf8) ?? ""
                try check(aggA.contains("Hello world") && aggO.contains("Hello world"), "Codex aggregator failed")
            }),

            ("Launch at Login LaunchAgent plist create/check/remove in isolated temp dir", {
                let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("open-ag-login-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: tmp) }
                try check(!SystemOps.isLaunchAtLoginEnabled(homeDirectory: tmp), "Should be disabled initially")
                try SystemOps.setLaunchAtLogin(true, appPath: "/Applications/Open AGManager.app", homeDirectory: tmp)
                try check(SystemOps.isLaunchAtLoginEnabled(homeDirectory: tmp), "Should be enabled after set(true)")
                let plistText = try String(contentsOf: SystemOps.launchAgentURL(homeDirectory: tmp), encoding: .utf8)
                try check(plistText.contains("com.nelkio.openagmanager.gui") && plistText.contains("RunAtLoad"), "Plist content invalid")
                try SystemOps.setLaunchAtLogin(false, homeDirectory: tmp)
                try check(!SystemOps.isLaunchAtLoginEnabled(homeDirectory: tmp), "Should be disabled after set(false)")
            }),

            ("Portable agy accounts batch export & import (no API keys, multi-format + dedup)", {
                let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("open-ag-export-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: tmp) }
                try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

                let srcStore = AccountStore(fileURL: tmp.appendingPathComponent("src.json"))
                let acc1 = ManagedAccount(email: "first@gmail.com", name: "First", token: OAuthTokenData(accessToken: "a1", refreshToken: "1//rt_first"))
                let acc2 = ManagedAccount(email: "second@gmail.com", name: "Second", token: OAuthTokenData(accessToken: "a2", refreshToken: "1//rt_second"))
                try srcStore.upsert(acc1)
                try srcStore.upsert(acc2)

                let exportURL = tmp.appendingPathComponent("export.json")
                let exportedCount = try srcStore.exportToFile(exportURL)
                try check(exportedCount == 2, "Expected 2 exported accounts")
                let exportedData = try Data(contentsOf: exportURL)
                let exportedText = String(data: exportedData, encoding: .utf8) ?? ""
                try check(exportedText.contains("open-ag-accounts-v1") && exportedText.contains("1//rt_first") && !exportedText.contains("apiKey"), "Export format invalid")

                // Batch import into clean destination store (simulating another Mac)
                let dstStore = AccountStore(fileURL: tmp.appendingPathComponent("dst.json"))
                let parsed = AccountStore.parseImportEntries(from: exportedData)
                try check(parsed.count == 2, "Expected 2 parsed entries")
                let res1 = try dstStore.importNamedEntries(parsed)
                try check(res1.imported == 2 && res1.updated == 0 && res1.total == 2, "Batch import failed: \(res1)")

                // Re-importing same bundle updates without duplicating
                let res2 = try dstStore.importNamedEntries(parsed)
                try check(res2.imported == 0 && res2.updated == 2 && res2.total == 2, "Batch re-import dedup failed: \(res2)")

                // Plain text refresh token parsing (with and without email prefix)
                let txt = "third@gmail.com:1//rt_third\n1//rt_raw_only\n"
                let txtParsed = AccountStore.parseImportEntries(from: Data(txt.utf8))
                try check(txtParsed.count == 2 && txtParsed[0].email == "third@gmail.com" && txtParsed[1].email == nil, "Plain-text batch parse failed")
            }),

            ("LocalProxyServer live HTTP endpoints (/health, /v1/models, /v1/messages/count_tokens, auth)", {
                let cfg = ProxyConfig(port: 0, apiKey: "secret-key", requireAuth: true)
                let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
                defer { try? FileManager.default.removeItem(at: dir) }
                let store = CodexAuthStore(fileURL: dir.appendingPathComponent("auth.json"), homeDirectory: dir)
                let server = LocalProxyServer(config: cfg, accounts: [], codexStore: store)
                try server.start(port: 0)
                defer { server.stop() }
                let port = server.activePort
                try check(port > 0, "Ephemeral port not bound")

                let (hData, hResp) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/health")!)
                try check((hResp as? HTTPURLResponse)?.statusCode == 200, "/health expected 200")
                try check((String(data: hData, encoding: .utf8) ?? "").contains("\"status\":\"ok\""), "/health body invalid")

                // Without key -> 401
                let (_, mUnauth) = try await URLSession.shared.data(from: URL(string: "http://127.0.0.1:\(port)/v1/models")!)
                try check((mUnauth as? HTTPURLResponse)?.statusCode == 401, "Expected 401 when requireAuth=true")

                // With key -> 200
                var mReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/models")!)
                mReq.setValue("Bearer secret-key", forHTTPHeaderField: "Authorization")
                let (mData, mResp) = try await URLSession.shared.data(for: mReq)
                try check((mResp as? HTTPURLResponse)?.statusCode == 200, "/v1/models expected 200")
                try check((String(data: mData, encoding: .utf8) ?? "").contains("ag/claude-sonnet-5-5"), "/v1/models missing model")

                // count_tokens
                var ctReq = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/messages/count_tokens")!)
                ctReq.httpMethod = "POST"
                ctReq.setValue("secret-key", forHTTPHeaderField: "x-api-key")
                ctReq.setValue("application/json", forHTTPHeaderField: "Content-Type")
                ctReq.httpBody = Data("{\"messages\":[{\"role\":\"user\",\"content\":\"hello world\"}]}".utf8)
                let (ctData, ctResp) = try await URLSession.shared.data(for: ctReq)
                try check((ctResp as? HTTPURLResponse)?.statusCode == 200, "count_tokens expected 200")
                try check((String(data: ctData, encoding: .utf8) ?? "").contains("input_tokens"), "count_tokens body invalid")
            }),

            ("UsageStatsStore & UsageAnalytics persistence, aggregation, CSV/JSON export", {
                let tmp = FileManager.default.temporaryDirectory.appendingPathComponent("open-ag-stats-\(UUID().uuidString)", isDirectory: true)
                defer { try? FileManager.default.removeItem(at: tmp) }
                try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)

                let store = UsageStatsStore(fileURL: tmp.appendingPathComponent("usage_stats.json"))
                let now = Date()
                let log1 = ProxyRequestLog(
                    timestamp: now.addingTimeInterval(-300),
                    method: "POST",
                    path: "/v1/messages",
                    requestedModel: "gemini-4-neon",
                    resolvedModel: "gemini-4-neon-xhigh",
                    routeLabel: "dev@example.com",
                    statusCode: 200,
                    durationMs: 1200,
                    ttftMs: 280,
                    inputTokens: 4000,
                    outputTokens: 600,
                    cacheReadTokens: 2500
                )
                let log2 = ProxyRequestLog(
                    timestamp: now.addingTimeInterval(-60),
                    method: "POST",
                    path: "/v1/messages",
                    requestedModel: "gpt-6.2-sol",
                    resolvedModel: "gpt-6.2-sol (high)",
                    routeLabel: "Codex (dev@example.com)",
                    statusCode: 200,
                    durationMs: 1600,
                    ttftMs: 360,
                    inputTokens: 2000,
                    outputTokens: 400
                )
                _ = try store.append(UsageEvent.from(log: log1), now: now)
                _ = try store.append(UsageEvent.from(log: log2), now: now)
                let loaded = store.load().events
                try check(loaded.count == 2, "Expected 2 persisted events")

                let snap = UsageAnalytics.compute(events: loaded, range: .day24h, now: now)
                try check(snap.summary.totalTokens == 7000 && snap.summary.totalRequests == 2, "Summary mismatch")
                try check(snap.providers.count == 2 && snap.efforts.count == 2, "Breakdown mismatch")
                try check(UsageStatsStore.exportCSV(events: loaded).contains("gemini-4-neon"), "CSV export invalid")
                try store.clear()
                try check(store.load().events.isEmpty, "Clear failed")
            })
        ]

        for (name, fn) in tests {
            if await runTest(name, fn) { passed += 1 } else { failed += 1 }
        }

        print("=== Summary: \(passed) passed, \(failed) failed ===")
        exit(failed == 0 ? 0 : 1)
    }

    static func runLiveCheck() async throws {
        setbuf(stdout, nil)
        print("=== Live Quota & Tier Check ===")
        let store = AccountStore()
        var db: AccountsDatabase
        do { db = try store.loadChecked() }
        catch { print("LOAD_ERROR: \(error)"); exit(1) }
        if db.accounts.isEmpty {
            do {
                let res = try store.importFromAntigravityTools()
                print("IMPORT: added=\(res.imported) updated=\(res.updated) total=\(res.total) -> \(store.fileURL.path)")
                db = try store.loadChecked()
            } catch {
                print("IMPORT_ERROR: \(error)")
                exit(1)
            }
        }
        let activeSnap = CLICredentialStore.readLocalFileCredentials()
        print("LOCAL_CLI_FILE_PRESENT: \(activeSnap != nil)")

        try check(!db.accounts.isEmpty, "No accounts available after import")
        var successes = 0
        for original in ManagedAccount.sortedForDisplay(db.accounts) {
            do {
                let acc = try await AGYPoolRefresh.probe(original, store: store)
                guard let q = acc.quota, q.refreshID != nil, q.refreshID != original.quota?.refreshID,
                      !q.needsVerification, !q.isForbidden else { throw TestFailure(description: "Quota not verified") }
                successes += 1
                let groups = q.quotaGroups.map { "\($0.displayName)=\($0.buckets.map(\.percentage).min() ?? 0)%" }.joined(separator: ", ")
                let models = q.models.map(\.label).joined(separator: ", ")
                let verif = q.needsVerification ? " VERIFY(hasURL=\(q.validationURL != nil))" : ""
                print(terminalSafe("OK: \(acc.email) [\(acc.tierBadgeText ?? "—")]\(verif) groups=[\(groups)] models=[\(models)]"))
            } catch { print(terminalSafe("ERR: \(original.email) -> \(error)")) }
        }
        try check(successes == db.accounts.count, "Only \(successes)/\(db.accounts.count) quota probes were verified and saved")
        print(terminalSafe("SAVED: \(successes) accounts to \(store.fileURL.path)"))
    }

    static func runLiveProxyCheck() async throws {
        setbuf(stdout, nil)
        print("=== Live Proxy End-to-End Check (All Providers + Cross-Protocol + Streaming) ===")
        let accounts = try AccountStore().loadChecked().accounts
        try check(!accounts.isEmpty, "No accounts for Antigravity test")
        var cfg = try ProxyConfigStore().loadChecked()
        cfg.port = 0
        cfg.requireAuth = true
        cfg.apiKey = UUID().uuidString + UUID().uuidString
        let server = LocalProxyServer(config: cfg, accounts: accounts)
        let checks = LiveChecks(server: server, config: cfg, accounts: accounts)
        do {
            try server.start(port: 0)
        } catch {
            print("START_ERR: \(error)")
            exit(1)
        }
        defer { server.stop() }
        let port = server.activePort
        print("PROXY_BOUND: http://127.0.0.1:\(port) (providers=\(cfg.providers.count), accounts=\(accounts.count))")

        func post(_ path: String, _ jsonBody: String) async throws -> (Int, String) {
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)\(path)")!)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer \(cfg.apiKey)", forHTTPHeaderField: "Authorization")
            req.httpBody = Data(jsonBody.utf8)
            let (data, resp) = try await URLSession.shared.data(for: req)
            let code = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard code == 200, let request = try JSONSerialization.jsonObject(with: Data(jsonBody.utf8)) as? [String: Any],
                  let model = request["model"] as? String else { throw TestFailure(description: "HTTP \(code) on \(path)") }
            let streaming = request["stream"] as? Bool == true
            try await checks.verify(model: model, streaming: streaming)
            if streaming { return (code, String(decoding: data, as: UTF8.self)) }
            guard let obj = try JSONSerialization.jsonObject(with: data) as? [String: Any], obj["role"] as? String == "assistant",
                  obj["error"] == nil, let content = obj["content"] as? [[String: Any]] else {
                throw TestFailure(description: "Missing assistant response for \(model)")
            }
            let text = content.compactMap { ($0["type"] as? String) == "text" ? $0["text"] as? String : nil }.joined()
            return (code, text.trimmingCharacters(in: .whitespacesAndNewlines))
        }

        func extractSSEText(_ sse: String, anthropic: Bool = false) throws -> String {
            var out = ""
            var started = false
            var completed = false
            var finishedChoice = false
            for line in sse.split(whereSeparator: \.isNewline) {
                let t = line.trimmingCharacters(in: .whitespacesAndNewlines)
                guard t.hasPrefix("data:") else { continue }
                let payload = t.dropFirst(5).trimmingCharacters(in: .whitespaces)
                if payload.isEmpty { continue }
                try check(!completed, "Unexpected data after stream completion")
                if !anthropic && payload == "[DONE]" {
                    try check(finishedChoice, "Missing OpenAI finish event")
                    completed = true
                    continue
                }
                guard let obj = try JSONSerialization.jsonObject(with: Data(payload.utf8)) as? [String: Any],
                      obj["error"] == nil else { throw TestFailure(description: "Invalid stream event") }
                let kind = obj["type"] as? String
                if anthropic && kind == "message_start" {
                    let message = obj["message"] as? [String: Any]
                    try check(!started && message?["role"] as? String == "assistant", "Expected assistant message")
                    started = true
                } else if anthropic && kind == "message_stop" { completed = started }
                else if anthropic && started && kind == "content_block_delta",
                        let delta = obj["delta"] as? [String: Any], delta["type"] as? String == "text_delta",
                        let txt = delta["text"] as? String {
                    out += txt
                } else if !anthropic, let choices = obj["choices"] as? [[String: Any]],
                          let choice = choices.first, let delta = choice["delta"] as? [String: Any] {
                    try check(!finishedChoice, "Unexpected delta after finish")
                    if let role = delta["role"] as? String {
                        try check(role == "assistant", "Unexpected stream role")
                        started = true
                    }
                    if let txt = delta["content"] as? String {
                        try check(started, "Content before assistant role")
                        out += txt
                    }
                    if let reason = choice["finish_reason"] as? String {
                        try check(reason == "stop", "Incomplete OpenAI response")
                        finishedChoice = true
                    }
                }
            }
            try check(started && completed, "Incomplete stream")
            return out.trimmingCharacters(in: .whitespacesAndNewlines)
        }

        do {
            // 1. Cross-protocol Anthropic client -> DeepSeek (OpenAI upstream) non-stream + stream
            let (c1, b1) = try await post("/v1/messages", """
            {"model":"deepseek-chat","max_tokens":32,"messages":[{"role":"user","content":"Reply with exactly: DEEPSEEK_OK"}]}
            """)
            try check(c1 == 200 && b1 == "DEEPSEEK_OK", "DeepSeek assistant marker missing")

            let (c1s, b1s) = try await post("/v1/messages", """
            {"model":"deepseek-chat","stream":true,"max_tokens":32,"messages":[{"role":"user","content":"Reply with exactly: DS_SSE"}]}
            """)
            let dsText = try extractSSEText(b1s, anthropic: true)
            try check(c1s == 200 && dsText == "DS_SSE", "DeepSeek stream marker missing")

            // 2. Native Swift Codex backend (direct ChatGPT Responses API, NO 18765 daemon!) via Anthropic & OpenAI (stream + non-stream)
            let (c2a, b2a) = try await post("/v1/messages", """
            {"model":"gpt-6.2-sol","max_tokens":32,"messages":[{"role":"user","content":"Reply with exactly: NATIVE_CODEX_A"}]}
            """)
            try check(c2a == 200 && b2a == "NATIVE_CODEX_A", "Codex assistant marker missing")

            let (c2s, b2s) = try await post("/v1/chat/completions", """
            {"model":"gpt-6.2-sol","stream":true,"max_tokens":32,"messages":[{"role":"user","content":"Reply with exactly: NATIVE_CODEX_SSE"}]}
            """)
            let cxText = try extractSSEText(b2s)
            try check(c2s == 200 && cxText == "NATIVE_CODEX_SSE", "Codex stream marker missing")

            // 3. Anthropic client -> SKD API (Anthropic passthrough)
            let (c3, b3) = try await post("/v1/messages", """
            {"model":"claude-opus-5-5","max_tokens":32,"messages":[{"role":"user","content":"Reply with exactly: SKD_OK"}]}
            """)
            try check(c3 == 200 && b3 == "SKD_OK", "SKD assistant marker missing")

            // 4. OpenAI client -> Antigravity Pool (Gemini 4 Hydrogen streaming SSE)
            let (c4, b4) = try await post("/v1/chat/completions", """
            {"model":"gemini-4-hydrogen-low","stream":true,"max_tokens":256,"messages":[{"role":"user","content":"Reply with exactly: AG_SSE_OK"}]}
            """)
            let agText = try extractSSEText(b4)
            try check(c4 == 200 && agText == "AG_SSE_OK", "Antigravity stream marker missing")
        }
        try checks.checkPersistence()
        print("=== LIVE PROXY CHECK PASSED ===")
    }

    /// Runs a real 6-turn single-chat test switching models every turn:
    /// Gemini 4 Neon -> GPT 6.2 Astra -> GPT 6.2 Sol -> DeepSeek V4 Pro -> DeepSeek Flash -> SKD Claude Opus 5.5
    /// Pass `--exclude-email=someone@example.com` to skip a specific account.
    private static var excluded: Set<String> {
        Set(
            CommandLine.arguments
                .filter { $0.hasPrefix("--exclude-email=") }
                .map { String($0.dropFirst("--exclude-email=".count)).lowercased() }
        )
    }

    static func runLiveMidChatSwitchTest() async throws {
        setbuf(stdout, nil)
        print("=== Live Mid-Chat Model Switching Test (6 turns in 1 chat) ===")
        let accounts = try AccountStore().loadChecked().accounts.filter { !excluded.contains($0.email.lowercased()) }
        try check(!accounts.isEmpty, "No accounts for switch test")
        var cfg = try ProxyConfigStore().loadChecked()
        cfg.port = 0
        cfg.requireAuth = true
        cfg.apiKey = UUID().uuidString + UUID().uuidString
        cfg.antigravityEnabled = true
        cfg.codexEnabled = true

        let server = LocalProxyServer(config: cfg, accounts: accounts)
        let checks = LiveChecks(server: server, config: cfg, accounts: accounts)
        do {
            try server.start(port: 0)
        } catch {
            print("START_ERR: \(error)")
            exit(1)
        }
        defer { server.stop() }
        let port = server.activePort

        var messages: [[String: Any]] = []

        func sendTurn(model: String, userText: String) async throws -> String {
            messages.append(["role": "user", "content": userText])
            let bodyObj: [String: Any] = [
                "model": model,
                "system": "You are a concise assistant. Follow instructions exactly.",
                "max_tokens": 256,
                "messages": messages
            ]
            var req = URLRequest(url: URL(string: "http://127.0.0.1:\(port)/v1/messages")!)
            req.httpMethod = "POST"
            req.setValue("application/json", forHTTPHeaderField: "Content-Type")
            req.setValue("Bearer \(cfg.apiKey)", forHTTPHeaderField: "Authorization")
            req.httpBody = try JSONSerialization.data(withJSONObject: bodyObj)
            let (data, resp) = try await URLSession.shared.data(for: req)
            let status = (resp as? HTTPURLResponse)?.statusCode ?? 0
            guard status == 200,
                  let obj = (try? JSONSerialization.jsonObject(with: data)) as? [String: Any],
                  obj["role"] as? String == "assistant", obj["error"] == nil,
                  let content = obj["content"] as? [[String: Any]] else {
                throw TestFailure(description: "Invalid assistant response for \(model) (HTTP \(status))")
            }
            try await checks.verify(model: model, streaming: false)
            // Replay exact returned content blocks (including thinking blocks!) into next turn, just like Claude Code!
            messages.append(["role": "assistant", "content": content])
            let texts = content.compactMap { ($0["type"] as? String) == "text" ? ($0["text"] as? String) : nil }
            return texts.joined().trimmingCharacters(in: .whitespacesAndNewlines)
        }

        do {
            let r1 = try await sendTurn(model: "gemini-4-neon-high", userText: "Remember code 1: ALPHA77. Reply OK1.")
            try check(r1 == "OK1", "Gemini missed OK1")
            print("  [Turn 1 | Gemini 4 Neon] -> \(r1.replacingOccurrences(of: "\n", with: " "))")

            let r2 = try await sendTurn(model: "gpt-6.2-astra", userText: "Remember code 2: BETA88. Reply OK2.")
            try check(r2 == "OK2", "Astra missed OK2")
            print("  [Turn 2 | GPT 6.2 Astra] -> \(r2.replacingOccurrences(of: "\n", with: " "))")

            let r3 = try await sendTurn(model: "gpt-6.2-sol", userText: "Remember code 3: GAMMA99. Reply OK3.")
            try check(r3 == "OK3", "Sol missed OK3")
            print("  [Turn 3 | GPT 6.2 Sol]   -> \(r3.replacingOccurrences(of: "\n", with: " "))")

            let r4 = try await sendTurn(model: "deepseek-v4-pro", userText: "List all 3 remembered codes separated by commas.")
            let codes = ["ALPHA77", "BETA88", "GAMMA99"]
            try check(r4.components(separatedBy: ",").map { $0.trimmingCharacters(in: .whitespacesAndNewlines) } == codes,
                      "DeepSeek V4 Pro missed context")

            let r4b = try await sendTurn(model: "deepseek-flash", userText: "Say FLASH_OK and repeat code 1.")
            func markers(_ text: String) -> [String] {
                text.split(whereSeparator: { !$0.isLetter && !$0.isNumber && $0 != "_" }).map(String.init)
            }
            try check(markers(r4b).contains("FLASH_OK") && markers(r4b).contains(codes[0]), "DeepSeek Flash missed marker or context")

            let r5 = try await sendTurn(model: "claude-opus-5-5", userText: "Repeat the same 3 codes once more.")
            try check(codes.allSatisfy(markers(r5).contains), "SKD Opus missed context")
            try checks.checkPersistence()
            print("=== 6-TURN MID-CHAT SWITCH TEST PASSED ===")
        }
    }

    static func runServeProxy(port: Int, allowUnauthenticated: Bool) async throws {
        setbuf(stdout, nil)
        let accounts = try AccountStore().loadChecked().accounts.filter { !excluded.contains($0.email.lowercased()) }
        var cfg = try ProxyConfigStore().loadChecked()
        try check(cfg.requireAuth || allowUnauthenticated, "Unauthenticated serving requires --allow-unauthenticated")
        try cfg.validate()
        cfg.port = port
        let server = LocalProxyServer(config: cfg, accounts: accounts)
        let checks = LiveChecks(server: server, config: cfg, accounts: accounts, serving: true)
        do {
            try server.start(port: port)
            print("SERVING: http://127.0.0.1:\(server.activePort)")
            defer { server.stop() }
            try await Task.sleep(nanoseconds: 30_000_000_000)
            try checks.checkPersistence()
        } catch {
            print("SERVE_ERR: \(error)")
            exit(1)
        }
    }

    static func runSyncClients() throws {
        let accounts = try AccountStore().loadChecked().accounts
        let configStore = ProxyConfigStore()
        try check(FileManager.default.fileExists(atPath: configStore.fileURL.path), "Missing proxy configuration")
        let cfg = try configStore.loadChecked()
        try cfg.validate()
        let models = cfg.catalogModels(accounts: accounts)
        let model = cfg.activeDefaultModel
        do {
            try ClientConfigHelper.applyToClaudeCode(baseURL: cfg.baseURL, apiKey: cfg.apiKey, model: model, models: models)
            try ClientConfigHelper.applyToOpenCode(baseURL: cfg.baseURL, apiKey: cfg.apiKey, defaultModel: model, models: models)
            try ClientConfigHelper.applyToPi(baseURL: cfg.baseURL, apiKey: cfg.apiKey, defaultModel: model, models: models)
            print(terminalSafe("SYNCED_ALL_CLIENTS: default=\(model), models=\(models.count) [\(models.map(\.id).joined(separator: ", "))]"))
        } catch {
            print("SYNC_ERR: \(error)")
            exit(1)
        }
    }
}
