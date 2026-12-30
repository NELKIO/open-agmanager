import SwiftUI
import AppKit
import UniformTypeIdentifiers
import OpenAGCore

struct ProxyTabView: View {
    @ObservedObject var engine: ProxyEngine
    @ObservedObject var accounts: AccountsEngine

    @State private var portText: String = ""
    @State private var activeSheet: ProxySheet?
    @State private var codexAccountToDelete: CodexAccount? = nil
    @State private var importCodexJSONText = ""
    @State private var bulkVaultText = ""
    @State private var importError: String?
    @State private var sheetGeneration = UUID()
    @State private var importing = false
    @State private var requireAuth = false
    @State private var proxyKey = ""

    private enum ProxySheet: Identifiable {
        case provider, route, importCodex, bulkVault
        case vault(CodexAccount)

        var id: String {
            switch self {
            case .provider: return "provider"
            case .route: return "route"
            case .importCodex: return "importCodex"
            case .bulkVault: return "bulkVault"
            case .vault(let account): return "vault-\(account.id)"
            }
        }
    }

    // Add / Edit Provider fields
    @State private var editingProviderId: String? = nil
    @State private var provName = ""
    @State private var provProtocol: ProviderProtocol = .openai
    @State private var provBaseURL = ""
    @State private var provAPIKey = ""
    @State private var provDefaultModel = ""
    @State private var provExtraModels = ""
    @State private var provEnabled = true

    // Add Route fields
    @State private var routePattern = ""
    @State private var routeTargetId = ProxyConfig.antigravityTargetId
    @State private var routeRewriteModel = ""

    private var antigravityModels: [(id: String, label: String)] {
        var list: [(id: String, label: String)] = [
            ("ag/claude-sonnet-5-5", "Claude Sonnet 5.5"),
            ("ag/claude-opus-5-5", "Claude Opus 5.5"),
            ("gemini-4-neon", "Gemini 4 Neon"),
            ("gemini-4-carbon", "Gemini 4 Carbon"),
            ("gemini-helium", "Gemini Helium"),
            ("gemini-4-hydrogen", "Gemini 4 Hydrogen"),
            ("gemini-3-flash", "Gemini 3 Flash")
        ]
        let current = engine.config.defaultAntigravityModel
        if !current.isEmpty, !list.contains(where: { $0.id == current }) {
            list.append((current, UsageAnalytics.humanModelName(for: UsageEvent.parseModelAndEffort(current).baseModel)))
        }
        return list
    }

    private var codexPickerModels: [CatalogModel] {
        var list = engine.codexPickerModels
        let current = engine.config.defaultCodexModel
        if !current.isEmpty, !list.contains(where: { $0.id == current }) {
            list.append(CatalogModel(id: current, name: current, providerLabel: "Codex"))
        }
        return list
    }

    var body: some View {
        VStack(spacing: 0) {
            statusToolbar.disabled(!engine.canEditConfig)
            Divider()
            if let error = engine.configError {
                HStack {
                    Text(error).font(.caption).foregroundStyle(.orange)
                    Spacer()
                    Button("Retry") { engine.loadConfiguration() }.disabled(engine.changingConfig)
                }.padding(12)
            }

            if let banner = engine.banner {
                HStack(spacing: 8) {
                    Image(systemName: banner.isError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .foregroundStyle(banner.isError ? .orange : .green)
                        .font(.system(size: 11.5))
                    Text(banner.message)
                        .font(.system(size: 11))
                        .foregroundStyle(.primary)
                    Spacer()
                }
                .padding(.horizontal, 16)
                .padding(.vertical, 7)
                .background((banner.isError ? Color.orange : Color.green).opacity(0.1))
                Divider()
            }

            ScrollView {
                VStack(spacing: 12) {
                    quickConnectCard
                    upstreamsCard
                    routingCard
                    trafficCard
                }
                .padding(16)
            }
            .disabled(!engine.canEditConfig)
        }
        .onAppear {
            proxyKey = engine.config.apiKey
            requireAuth = engine.config.requireAuth
            portText = String(engine.config.port)
            engine.refreshClientStatuses()
            engine.refreshBrowserProfiles()
            Task { await engine.refreshCodexQuotasIfStale() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            engine.refreshBrowserProfiles()
        }
        .onChange(of: engine.config.port) { newPort in
            portText = String(newPort)
        }
        .onChange(of: engine.config) { config in
            proxyKey = config.apiKey
            requireAuth = config.requireAuth
        }
        .sheet(item: $activeSheet, onDismiss: {
            sheetGeneration = UUID()
            importing = false
            importCodexJSONText = ""
            bulkVaultText = ""
            provAPIKey = ""
            importError = nil
        }) { sheet in
            switch sheet {
            case .provider: addProviderSheet
            case .route: addRouteSheet
            case .importCodex: importCodexSheet
            case .bulkVault: bulkVaultSheet
            case .vault(let acc):
                let existing = engine.vaultCredential(for: acc)
                CodexVaultSheetView(
                    account: acc,
                    existing: existing,
                    hasProfileData: engine.hasBrowserProfileData(for: acc),
                    onSave: { engine.saveCodexVaultCredential($0) },
                    onDelete: { engine.deleteCodexVaultCredential(for: acc) },
                    onOpenBrowser: { engine.openCodexBrowserProfile(for: acc.id) },
                    onReauthInBrowser: { engine.signInCodexAccount(openBrowser: false, isolatedProfileAccountId: acc.id) }
                )
            }
        }
        .alert(
            "Remove ChatGPT account?",
            isPresented: Binding(
                get: { codexAccountToDelete != nil },
                set: { if !$0 { codexAccountToDelete = nil } }
            ),
            presenting: codexAccountToDelete
        ) { acc in
            Button("Remove", role: .destructive) {
                engine.removeCodexAccount(id: acc.id)
                codexAccountToDelete = nil
            }
            Button("Cancel", role: .cancel) {
                codexAccountToDelete = nil
            }
        } message: { acc in
            Text("Removes \(acc.displayEmail) from Open AGManager's Codex pool. Your ChatGPT account and ~/.codex/auth.json are not deleted.")
        }
    }

    // MARK: - Top Status Bar

    private func submitPort() {
        if let port = Int(portText.trimmingCharacters(in: .whitespacesAndNewlines)), (1024...65535).contains(port) {
            engine.updatePort(port)
        }
        portText = String(engine.config.port)
    }

    private var statusToolbar: some View {
        HStack(spacing: 10) {
            HStack(spacing: 6) {
                Circle()
                    .fill(engine.isRunning ? Color.green : Color.secondary.opacity(0.4))
                    .frame(width: 8, height: 8)

                Button {
                    engine.copyBaseURL()
                } label: {
                    Text(engine.baseURL)
                        .font(.system(size: 12, weight: .medium, design: .monospaced))
                        .foregroundStyle(engine.isRunning ? .primary : .secondary)
                }
                .buttonStyle(.plain)
                .help("Click to copy base URL")

                if engine.isRunning {
                    Text("LIVE")
                        .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                        .foregroundStyle(.green)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Color.green.opacity(0.14), in: Capsule())
                }
            }

            Spacer()

            HStack(spacing: 4) {
                Text("Port")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                TextField("8317", text: $portText)
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))
                    .frame(width: 58)
                    .onSubmit { submitPort() }
            }

            Button {
                if engine.isRunning {
                    engine.stopServer()
                } else {
                    let port = Int(portText.trimmingCharacters(in: .whitespacesAndNewlines))
                    engine.startServer(port: port.flatMap { (1024...65535).contains($0) ? $0 : nil })
                }
            } label: {
                Label(engine.isRunning ? "Stop Proxy" : "Start Proxy",
                      systemImage: engine.isRunning ? "stop.fill" : "play.fill")
            }
            .buttonStyle(.borderedProminent)
            .tint(engine.isRunning ? .orange : .green)
            .controlSize(.small)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
    }

    // MARK: - Quick Connect (Claude Code / OpenCode / Pi)

    private var quickConnectCard: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Client Integration", systemImage: "cable.connector")
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                Text("Default model: \(engine.config.activeDefaultModel)")
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                Button {
                    engine.copyBaseURL()
                } label: {
                    Label("Copy URL", systemImage: "link")
                }
                .buttonStyle(.bordered)
                .controlSize(.mini)
            }

            HStack {
                Toggle("Require API key", isOn: $requireAuth)
                SecureField("Local proxy API key", text: $proxyKey)
                Button("Save Authentication") { engine.updateAPIKey(proxyKey, requireAuth: requireAuth) }
                    .disabled(!ProxyConfig(apiKey: proxyKey, requireAuth: requireAuth).hasValidAuthentication)
                    .help("Authentication requires a nonempty, non-default API key.")
            }
            .controlSize(.small)

            HStack(spacing: 8) {
                clientApplyButton(
                    name: "Claude Code",
                    isLinked: engine.isClaudeCodeLinked,
                    onApply: { engine.applyToClaudeCode() },
                    onReset: { engine.resetClaudeCodeToPro() }
                )

                clientApplyButton(
                    name: "OpenCode",
                    isLinked: engine.isOpenCodeLinked,
                    onApply: { engine.applyToOpenCode() },
                    onReset: { engine.resetOpenCode() }
                )

                clientApplyButton(
                    name: "Pi",
                    isLinked: engine.isPiLinked,
                    onApply: { engine.applyToPi() },
                    onReset: { engine.resetPi() }
                )

                Spacer()
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
    }

    private func clientApplyButton(
        name: String,
        isLinked: Bool,
        onApply: @escaping () -> Void,
        onReset: @escaping () -> Void
    ) -> some View {
        HStack(spacing: 4) {
            Button(action: onApply) {
                Label(
                    isLinked ? "\(name) Linked" : "Apply to \(name)",
                    systemImage: isLinked ? "checkmark.circle.fill" : "arrow.right.circle.fill"
                )
            }
            .buttonStyle(.borderedProminent)
            .tint(isLinked ? .green : .indigo)
            .controlSize(.small)
            .help("Apply OpenAG as the default provider for \(name)")

            if isLinked {
                Button(action: onReset) {
                    Image(systemName: "arrow.uturn.backward")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Reset \(name) proxy configuration")
            }
        }
    }

    // MARK: - Upstreams (Antigravity Pool + Custom API Providers)

    private var upstreamsCard: some View {
        let healthyAccounts = accounts.accounts.filter(\.isHealthyForUse)
        let pausedCount = accounts.accounts.filter(\.isDisabled).count

        return VStack(alignment: .leading, spacing: 10) {
            HStack {
                Label("Upstream Providers", systemImage: "network")
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                Button {
                    engine.setSessionLoadBalancing(!engine.config.sessionLoadBalancing)
                } label: {
                    Label(engine.config.sessionLoadBalancing ? "Balanced" : "Sticky",
                          systemImage: engine.config.sessionLoadBalancing ? "arrow.triangle.branch" : "pin.fill")
                        .lineLimit(1)
                        .fixedSize()
                }
                .controlSize(.small)
                .help("Codex & Antigravity only. Balanced pins each conversation to a healthy account. Sticky prefers one account per pool or model group, subject to tier and availability.")
                Button {
                    resetProviderForm()
                    activeSheet = .provider
                } label: {
                    Label("Add Provider", systemImage: "plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            // Built-in Antigravity Pool row
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.indigo.opacity(engine.config.antigravityEnabled ? 0.14 : 0.06))
                        .frame(width: 30, height: 30)
                    Image(systemName: "sparkles")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(engine.config.antigravityEnabled ? .indigo : .secondary)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("Antigravity Account Pool")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(engine.config.antigravityEnabled ? .primary : .secondary)
                            .lineLimit(1)
                        Text("\(healthyAccounts.count)/\(accounts.accounts.count) ready")
                            .fixedSize()
                            .font(.system(size: 10, weight: .semibold, design: .monospaced))
                            .foregroundStyle(healthyAccounts.isEmpty ? .orange : .green)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 1.5)
                            .background((healthyAccounts.isEmpty ? Color.orange : Color.green).opacity(0.14), in: Capsule())
                        if pausedCount > 0 {
                            Text("\(pausedCount) paused")
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Color.orange.opacity(0.12), in: Capsule())
                        }
                        if engine.config.antigravityEnabled && engine.config.defaultTargetId == ProxyConfig.antigravityTargetId {
                            Text("DEFAULT")
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(.indigo)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(Color.indigo.opacity(0.14), in: Capsule())
                        }
                    }
                    .lineLimit(1)
                    Text(engine.config.sessionLoadBalancing ? "Balanced · per-session affinity" : "Sticky · per model group")
                        .lineLimit(1)
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                Picker("Default", selection: Binding(
                    get: { engine.config.defaultAntigravityModel },
                    set: { engine.updateDefaultAntigravityModel($0) }
                )) {
                    ForEach(antigravityModels, id: \.id) { item in
                        Text(item.label).tag(item.id)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 145)
                .disabled(!engine.config.antigravityEnabled)

                if engine.config.antigravityEnabled && engine.config.defaultTargetId != ProxyConfig.antigravityTargetId {
                    Button("Set Default") {
                        engine.updateDefaultTarget(ProxyConfig.antigravityTargetId)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Toggle("", isOn: Binding(
                    get: { engine.config.antigravityEnabled },
                    set: { engine.setAntigravityEnabled($0) }
                ))
                .toggleStyle(.switch)
                .labelsHidden()
                .controlSize(.small)
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.03)))

            // Built-in Native Codex Multi-Account Pool (ChatGPT Plus/Pro Subscriptions)
            nativeCodexPoolCard

            // Custom Providers
            ForEach(engine.config.providers) { prov in
                HStack(spacing: 10) {
                    ZStack {
                        RoundedRectangle(cornerRadius: 8, style: .continuous)
                            .fill(Color.teal.opacity(0.14))
                            .frame(width: 30, height: 30)
                        Image(systemName: "key.fill")
                            .font(.system(size: 12, weight: .semibold))
                            .foregroundStyle(.teal)
                    }

                    VStack(alignment: .leading, spacing: 2) {
                        HStack(spacing: 6) {
                            Text(prov.name)
                                .font(.system(size: 12.5, weight: .semibold))
                                .foregroundStyle(prov.enabled ? .primary : .secondary)
                            Text(prov.protocolKind == .anthropic ? "Anthropic" : "OpenAI")
                                .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                                .foregroundStyle(.secondary)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(Color.secondary.opacity(0.12), in: Capsule())
                            if prov.allConfiguredModels.count > 1 {
                                Text("\(prov.allConfiguredModels.count) models")
                                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                                    .foregroundStyle(.teal)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(Color.teal.opacity(0.14), in: Capsule())
                            }
                            if prov.enabled && engine.config.defaultTargetId == prov.id {
                                Text("DEFAULT")
                                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(.indigo)
                                    .padding(.horizontal, 5)
                                    .padding(.vertical, 1.5)
                                    .background(Color.indigo.opacity(0.14), in: Capsule())
                            }
                        }
                        Text("\(prov.sanitizedDisplayURL)\(prov.allConfiguredModels.isEmpty ? "" : " · \(prov.allConfiguredModels.joined(separator: ", "))")")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer()

                    Button {
                        beginEditProvider(prov)
                        activeSheet = .provider
                    } label: {
                        Image(systemName: "pencil")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .help("Edit provider settings and models")

                    Button {
                        Task { await engine.fetchModels(forProviderId: prov.id) }
                    } label: {
                        if engine.fetchingProviderIds.contains(prov.id) {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.65)
                        } else {
                            Image(systemName: "arrow.triangle.2.circlepath")
                        }
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(engine.fetchingProviderIds.contains(prov.id))
                    .help("Fetch available models from /v1/models")

                    if prov.enabled && engine.config.defaultTargetId != prov.id {
                        Button("Set Default") {
                            engine.updateDefaultTarget(prov.id)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }

                    Toggle("", isOn: Binding(
                        get: { prov.enabled },
                        set: { _ in engine.toggleProvider(id: prov.id) }
                    ))
                    .toggleStyle(.switch)
                    .labelsHidden()
                    .controlSize(.small)

                    Button {
                        engine.deleteProvider(id: prov.id)
                    } label: {
                        Image(systemName: "trash")
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                    }
                    .buttonStyle(.plain)
                    .help("Remove provider")
                }
                .padding(10)
                .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.03)))
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
    }

    // MARK: - Native Codex Multi-Account Pool Card

    private var nativeCodexPoolCard: some View {
        TimelineView(.periodic(from: .now, by: 30)) { ctx in
            let nowSec = Int64(ctx.date.timeIntervalSince1970)
            let sessions = engine.codexActiveSessions
            let totalCount = engine.codexAccounts.count
            let readyCount = engine.codexAccounts.filter { $0.isHealthyForUse(now: nowSec) }.count
            let pausedCount = engine.codexAccounts.filter(\.disabled).count

            VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.green.opacity(engine.config.codexEnabled ? 0.14 : 0.06))
                        .frame(width: 30, height: 30)
                    Image(systemName: "cpu.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(engine.config.codexEnabled ? .green : .secondary)
                }

                VStack(alignment: .leading, spacing: 3) {
                    HStack(spacing: 6) {
                        Text("Native Codex (ChatGPT)")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(engine.config.codexEnabled ? .primary : .secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                        if totalCount > 0 {
                            let badgeText = totalCount == 1
                                ? (readyCount == 1 ? "1 ready" : "0/1 ready")
                                : "\(readyCount)/\(totalCount) ready"
                            Text(badgeText)
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(readyCount > 0 ? .green : .orange)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background((readyCount > 0 ? Color.green : Color.orange).opacity(0.14), in: Capsule())
                        } else {
                            Text("No accounts")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.orange)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Color.orange.opacity(0.14), in: Capsule())
                        }
                        if pausedCount > 0 {
                            Text("\(pausedCount) paused")
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(.orange)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Color.orange.opacity(0.12), in: Capsule())
                        }
                        if engine.config.codexEnabled && engine.config.defaultTargetId == ProxyConfig.codexTargetId {
                            Text("DEFAULT")
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(.indigo)
                                .lineLimit(1)
                                .fixedSize(horizontal: true, vertical: false)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(Color.indigo.opacity(0.14), in: Capsule())
                        }
                    }
                    Text(engine.config.sessionLoadBalancing ? "Balanced · per-session affinity" : "Sticky · preferred account by tier")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(1)
                }

                Spacer(minLength: 4)

                Picker("Codex Model", selection: Binding(
                    get: { engine.config.defaultCodexModel },
                    set: { engine.updateDefaultCodexModel($0) }
                )) {
                    ForEach(codexPickerModels, id: \.id) { item in
                        Text(item.name).tag(item.id)
                    }
                }
                .labelsHidden()
                .controlSize(.small)
                .frame(width: 120)
                .disabled(!engine.config.codexEnabled)

                Menu {
                    Button {
                        engine.signInCodexAccount(openBrowser: true)
                    } label: {
                        Label("Sign in with Browser (OAuth)", systemImage: "safari")
                    }
                    Button {
                        engine.reloadCodexAuth()
                    } label: {
                        Label("Import from ~/.codex/auth.json", systemImage: "terminal")
                    }
                    Button {
                        importCodexJSONText = ""
                        importError = nil
                        activeSheet = .importCodex
                    } label: {
                        Label("Import Account JSON / Clipboard…", systemImage: "square.and.arrow.down")
                    }
                    Button {
                        bulkVaultText = ""
                        importError = nil
                        activeSheet = .bulkVault
                    } label: {
                        Label("Save Login + 2FA to Local Vault…", systemImage: "key.fill")
                    }
                    if !engine.codexAccounts.isEmpty {
                        Divider()
                        Button {
                            engine.copyAllCodexAccountsExportJSON()
                        } label: {
                            Label("Copy All Accounts JSON", systemImage: "doc.on.doc")
                        }
                        Button {
                            presentCodexExportSavePanel(account: nil)
                        } label: {
                            Label("Export All Accounts to File…", systemImage: "square.and.arrow.up")
                        }
                    }
                } label: {
                    Label("Add", systemImage: "plus")
                }
                .menuStyle(.borderedButton)
                .controlSize(.small)
                .frame(minWidth: 74)
                .fixedSize(horizontal: true, vertical: false)
                .layoutPriority(2)
                .disabled(engine.isSigningInCodex)
                .help("Add, import, or export ChatGPT Codex accounts")

                Button {
                    Task { await engine.warmUpAllCodexAccounts() }
                } label: {
                    if engine.isWarmingUpAllCodex {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.65)
                    } else {
                        Image(systemName: "flame.fill")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
                .disabled(engine.codexAccounts.isEmpty || engine.isWarmingUpAllCodex)
                .help("Warm up ready ChatGPT accounts using latest Sol (low) / Luna (low) to start 5h timers")

                Button {
                    engine.refreshCodexPool()
                } label: {
                    if engine.isRefreshingCodexQuotas {
                        ProgressView()
                            .controlSize(.small)
                            .scaleEffect(0.65)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .fixedSize()
                .disabled(engine.isRefreshingCodexQuotas)
                .help("Refresh 5h/7d quotas & sync Codex models")

                if engine.config.codexEnabled && engine.config.defaultTargetId != ProxyConfig.codexTargetId {
                    Button("Set Default") {
                        engine.updateDefaultTarget(ProxyConfig.codexTargetId)
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                Toggle("", isOn: Binding(
                    get: { engine.config.codexEnabled },
                    set: { engine.setCodexEnabled($0) }
                ))
                .toggleStyle(.switch)
                .labelsHidden()
                .controlSize(.small)
            }

            if engine.isSigningInCodex {
                HStack(spacing: 8) {
                    ProgressView()
                        .controlSize(.small)
                        .scaleEffect(0.7)
                    Text("Waiting for ChatGPT sign-in (localhost:1455)… For a 2nd account, paste URL in Incognito or another browser profile.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                    Spacer()
                    Button("Copy URL") {
                        engine.copyCodexSignInURL()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                    Button("Cancel") {
                        engine.cancelCodexSignIn()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.mini)
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 7)
                .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(Color.green.opacity(0.08)))
                .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(Color.green.opacity(0.25), lineWidth: 1))
            }

            if !engine.codexAccounts.isEmpty {
                VStack(spacing: 5) {
                    ForEach(engine.codexAccounts) { acc in
                        codexAccountRow(acc, nowSec: nowSec, sessCount: sessions[acc.id] ?? 0)
                    }
                }
                .padding(.top, 2)
            }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.03)))
        }
    }

    private func codexAccountRow(_ acc: CodexAccount, nowSec: Int64, sessCount: Int) -> some View {
        let isActive = (acc.id == engine.activeCodexAccountId)
        let isWarming = engine.warmingUpCodexIds.contains(acc.id)
        let healthy = acc.isHealthyForUse(now: nowSec)
        let revoked = acc.isAuthRevoked
        let exhausted = !revoked && (acc.isInCooldown(now: nowSec) || acc.isQuotaExhausted(now: nowSec))
        let hasProfile = engine.hasBrowserProfileData(for: acc)
        let hasVault = engine.vaultCredential(for: acc) != nil
        let dotColor: Color = acc.disabled ? .secondary.opacity(0.45) : (revoked ? .red : (exhausted ? .orange : (isActive ? .green : .teal.opacity(0.75))))
        let plan = acc.normalizedPlan
        let planColor: Color = plan == "PRO" ? .purple : (plan == "PLUS" ? .green : .secondary)
        let p5 = acc.quota?.primaryRemainingPercent(now: nowSec)
        let p7 = acc.quota?.secondaryRemainingPercent(now: nowSec)
        let p5ResetStr: String? = acc.quota?.activePrimaryResetAt(now: nowSec).map { formatCodexReset($0, now: nowSec) }
        let p7ResetStr: String? = acc.quota?.activeSecondaryResetAt(now: nowSec).map { formatCodexReset($0, now: nowSec) }
        let resetText: String = {
            guard exhausted else { return "" }
            if let r = acc.nextResetAt(now: nowSec) {
                return "Limit · \(formatCodexReset(r, now: nowSec))"
            }
            return "Limit reached"
        }()
        let rowFill: Color = (isActive && healthy)
            ? Color.green.opacity(0.06)
            : Color(nsColor: .controlBackgroundColor).opacity(0.65)
        let rowStroke: Color = (isActive && healthy)
            ? Color.green.opacity(0.22)
            : Color.primary.opacity(0.06)

        return HStack(spacing: 7) {
            Circle()
                .fill(dotColor)
                .frame(width: 6.5, height: 6.5)

            Text(acc.displayEmail)
                .font(.system(size: 11, weight: isActive ? .semibold : .medium, design: .monospaced))
                .foregroundStyle(acc.disabled ? .secondary : .primary)
                .lineLimit(1)
                .truncationMode(.middle)

            if let plan {
                Text(plan)
                    .font(.system(size: 9, weight: .bold, design: .monospaced))
                    .foregroundStyle(planColor)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(planColor.opacity(0.13), in: Capsule())
            }

            if isActive && healthy {
                Text(engine.config.sessionLoadBalancing ? "PREF" : "ACTIVE")
                    .fixedSize()
                    .help("Preferred within its tier; individual sessions may use other accounts.")
                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(.green)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.green.opacity(0.14), in: Capsule())
            } else if acc.disabled {
                Text("PAUSED")
                    .fixedSize()
                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.orange.opacity(0.14), in: Capsule())
            }

            if sessCount > 0 && healthy {
                Text("\(sessCount) sess")
                    .fixedSize()
                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(.teal)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.teal.opacity(0.14), in: Capsule())
                    .help("\(sessCount) active session(s) pinned to this account for prompt cache affinity")
            }

            if hasProfile {
                Image(systemName: "globe")
                    .font(.system(size: 9.5))
                    .foregroundStyle(.green.opacity(0.85))
                    .help("Local Chrome profile data exists; sign-in not verified")
            }
            if hasVault {
                Button {
                    activeSheet = .vault(acc)
                } label: {
                    Image(systemName: "key.fill")
                        .font(.system(size: 9))
                        .foregroundStyle(.secondary)
                }
                .buttonStyle(.plain)
                .help("Open saved credentials & offline 2FA code")
            }

            Spacer(minLength: 4)

            if isWarming {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.6)
            }

            codexAccountQuotaBadges(
                accountId: acc.id,
                p5: p5,
                p5Reset: p5ResetStr,
                p7: p7,
                p7Reset: p7ResetStr,
                revoked: revoked,
                disabled: acc.disabled,
                exhausted: exhausted,
                resetText: resetText,
                healthy: healthy
            )
            codexAccountMenu(acc, isActive: isActive, isWarming: isWarming, hasProfile: hasProfile)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5.5)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(rowFill))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(rowStroke, lineWidth: 1))
        .opacity(acc.disabled ? 0.65 : 1.0)
    }

    @ViewBuilder
    private func codexAccountQuotaBadges(
        accountId: String,
        p5: Int?,
        p5Reset: String?,
        p7: Int?,
        p7Reset: String?,
        revoked: Bool,
        disabled: Bool,
        exhausted: Bool,
        resetText: String,
        healthy: Bool
    ) -> some View {
        if revoked {
            Button {
                engine.signInCodexAccount(openBrowser: false, isolatedProfileAccountId: accountId)
            } label: {
                Text("401 · Re-sign in")
                    .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(.red)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1.5)
                    .background(Color.red.opacity(0.14), in: Capsule())
            }
            .buttonStyle(.plain)
            .disabled(engine.isSigningInCodex)
            .help("OAuth token was revoked — click to re-sign in via this account's dedicated Chrome profile")
        } else if exhausted {
            Text(resetText)
                .font(.system(size: 9.5, weight: .semibold, design: .monospaced))
                .foregroundStyle(.orange)
                .padding(.horizontal, 5.5)
                .padding(.vertical, 1.5)
                .background(Color.orange.opacity(0.13), in: Capsule())
        }
        if let p5 {
            HStack(spacing: 3) {
                Text("5h")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                Text("\(p5)%")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(codexQuotaColor(p5))
                if let p5Reset, !exhausted {
                    Text("· \(p5Reset)")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
        }
        if let p7 {
            HStack(spacing: 3) {
                Text("7d")
                    .font(.system(size: 9.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                Text("\(p7)%")
                    .font(.system(size: 10, weight: .semibold, design: .monospaced))
                    .foregroundStyle(codexQuotaColor(p7))
                if let p7Reset {
                    Text("· \(p7Reset)")
                        .font(.system(size: 9, design: .monospaced))
                        .foregroundStyle(.secondary)
                }
            }
        }
        if p5 == nil && p7 == nil && !exhausted && !revoked && !disabled {
            Text(healthy ? "ready" : "error")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(healthy ? Color.secondary : Color.orange)
        }
    }

    private func codexAccountMenu(_ acc: CodexAccount, isActive: Bool, isWarming: Bool, hasProfile: Bool) -> some View {
        let warmModel = CodexAuthStore.warmUpModel(for: acc)
        return Menu {
            if !isActive && !acc.disabled {
                Button {
                    engine.setActiveCodexAccount(id: acc.id)
                } label: {
                    Label("Use Now (Set Active)", systemImage: "checkmark.circle")
                }
            }
            Button {
                Task { await engine.warmUpCodexAccount(id: acc.id) }
            } label: {
                Label("Warm Up (\(warmModel) · low)", systemImage: "flame.fill")
            }
            .disabled(isWarming || acc.disabled)
            Button {
                Task { await engine.refreshCodexQuota(for: acc.id) }
            } label: {
                Label("Refresh Quota", systemImage: "arrow.clockwise")
            }
            Divider()
            Button {
                engine.copyCodexAccountExportJSON(id: acc.id)
            } label: {
                Label("Copy Account JSON (Other Device)", systemImage: "doc.on.doc")
            }
            Button {
                presentCodexExportSavePanel(account: acc)
            } label: {
                Label("Export Account to File…", systemImage: "square.and.arrow.up")
            }
            Divider()
            Button {
                engine.openCodexBrowserProfile(for: acc.id)
            } label: {
                Label(
                    hasProfile ? "Open Dedicated Browser (local profile)" : "Open Dedicated Browser (chatgpt.com)",
                    systemImage: "globe"
                )
            }
            Button {
                engine.signInCodexAccount(openBrowser: false, isolatedProfileAccountId: acc.id)
            } label: {
                Label("Re-Sign In via Dedicated Browser", systemImage: "arrow.triangle.2.circlepath.circle")
            }
            .disabled(engine.isSigningInCodex)
            Button {
                activeSheet = .vault(acc)
            } label: {
                Label("Credentials & Offline 2FA…", systemImage: "key.fill")
            }
            Divider()
            Button {
                engine.toggleCodexAccountDisabled(id: acc.id)
            } label: {
                Label(acc.disabled ? "Resume in Pool" : "Pause in Pool", systemImage: acc.disabled ? "play.circle" : "pause.circle")
            }
            Button(role: .destructive) {
                codexAccountToDelete = acc
            } label: {
                Label("Remove Account", systemImage: "trash")
            }
        } label: {
            Image(systemName: "ellipsis.circle")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
        }
        .menuStyle(.borderlessButton)
        .fixedSize()
    }

    private func presentCodexExportSavePanel(account: CodexAccount?) {
        let panel = NSSavePanel()
        panel.allowedContentTypes = [.json]
        panel.canCreateDirectories = true
        if let account {
            let safeName = account.displayEmail.replacingOccurrences(of: "@", with: "_at_").replacingOccurrences(of: "/", with: "_")
            panel.nameFieldStringValue = "codex-\(safeName).json"
            panel.title = "Export ChatGPT Codex Account"
            panel.message = "Exports OAuth tokens (~/.codex/auth.json compatible, 0600). Vault passwords/2FA are never included."
        } else {
            panel.nameFieldStringValue = "openag-codex-accounts.json"
            panel.title = "Export All ChatGPT Codex Accounts"
            panel.message = "Exports OAuth tokens for all Codex accounts (0600). Vault passwords/2FA are never included."
        }
        guard panel.runModal() == .OK, let url = panel.url else { return }
        if let account {
            engine.exportCodexAccountJSON(id: account.id, to: url)
        } else {
            engine.exportAllCodexAccountsJSON(to: url)
        }
    }

    private var importCodexSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            HStack {
                Label("Import ChatGPT Codex Account", systemImage: "square.and.arrow.down")
                    .font(.system(size: 14, weight: .semibold))
                Spacer()
                Button("Load File…") {
                    let panel = NSOpenPanel()
                    panel.allowedContentTypes = [.json]
                    panel.allowsMultipleSelection = false
                    if panel.runModal() == .OK, let url = panel.url {
                        let generation = sheetGeneration
                        Task {
                            let text = try? await Task.detached { try String(contentsOf: url, encoding: .utf8) }.value
                            guard generation == sheetGeneration, activeSheet != nil else { return }
                            if let text { importCodexJSONText = text }
                            else { importError = "Could not read the selected file." }
                        }
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                Button("Paste Clipboard") {
                    if let str = NSPasteboard.general.string(forType: .string) {
                        importCodexJSONText = str
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }
            Text("Paste exported Open AGManager Codex JSON or ~/.codex/auth.json from another device.")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            TextEditor(text: $importCodexJSONText)
                .font(.system(size: 11, design: .monospaced))
                .frame(minHeight: 160)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.12)))
                .onChange(of: importCodexJSONText) { _ in importError = nil }
            if let importError {
                Text(importError).font(.caption).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel") { activeSheet = nil }
                    .keyboardShortcut(.cancelAction)
                Button("Import") {
                    submitImport(vault: false)
                }
                .buttonStyle(.borderedProminent)
                .disabled(importing || importCodexJSONText.isEmpty)
            }
        }
        .padding(18)
        .frame(width: 480)
    }

    private func submitImport(vault: Bool) {
        let generation = sheetGeneration
        let text = vault ? bulkVaultText : importCodexJSONText
        importing = true
        Task {
            let saved = vault ? await engine.importCodexVaultLines(text) : await engine.importCodexAccounts(text)
            guard generation == sheetGeneration else { return }
            importing = false
            if saved { activeSheet = nil }
            else { importError = engine.banner?.message ?? "Import failed." }
        }
    }

    private var bulkVaultSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Label("Save Login & Offline 2FA (Local Only)", systemImage: "key.fill")
                .font(.system(size: 14, weight: .semibold))
            Text("Stored locally at ~/Library/Application Support/OpenAGManager/codex_vault.json (0600). Never synced or exported with token JSON. Paste one or more lines: email | password | 2FA_secret [| mail_code_url]")
                .font(.system(size: 11))
                .foregroundStyle(.secondary)
            TextEditor(text: $bulkVaultText)
                .font(.system(size: 11, design: .monospaced))
                .frame(minHeight: 150)
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(Color.primary.opacity(0.12)))
                .onChange(of: bulkVaultText) { _ in importError = nil }
            if let importError {
                Text(importError).font(.caption).foregroundStyle(.red)
            }
            HStack {
                Spacer()
                Button("Cancel") { activeSheet = nil }
                    .keyboardShortcut(.cancelAction)
                Button("Save to Local Vault") {
                    submitImport(vault: true)
                }
                .buttonStyle(.borderedProminent)
                .disabled(importing || bulkVaultText.isEmpty)
            }
        }
        .padding(18)
        .frame(width: 500)
    }

    private func codexQuotaColor(_ pct: Int) -> Color {
        if pct <= 0 { return .red }
        if pct <= 25 { return .orange }
        return .green
    }

    private func formatCodexReset(_ unixSeconds: Int64, now: Int64) -> String {
        let diff = max(0, Int(unixSeconds - now))
        if diff <= 0 { return "ready" }
        let days = diff / 86_400
        let hours = (diff % 86_400) / 3600
        let mins = (diff % 3600) / 60
        if days > 0 { return "\(days)d \(hours)h" }
        if hours > 0 { return "\(hours)h \(mins)m" }
        return "\(max(1, mins))m"
    }

    // MARK: - Model Routing Rules

    private var routingCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Model Routing Rules", systemImage: "arrow.triangle.branch")
                    .font(.system(size: 12.5, weight: .semibold))
                Spacer()
                Button {
                    routePattern = ""
                    routeTargetId = defaultEnabledRouteTargetId
                    routeRewriteModel = ""
                    activeSheet = .route
                } label: {
                    Label("Add Rule", systemImage: "plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(defaultEnabledRouteTargetId.isEmpty)
            }

            if engine.config.modelRoutes.isEmpty {
                Text("Automatic routing checks exact custom models, then enabled model families. Unmatched requests fall back to the default upstream (\(engine.targetDisplayName(engine.config.defaultTargetId))). Add rules to route prefixes like deepseek* or gpt-* to a specific provider.")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            } else {
                ForEach(engine.config.modelRoutes) { rule in
                    HStack(spacing: 8) {
                        Text(rule.pattern)
                            .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background(Color.accentColor.opacity(0.12), in: RoundedRectangle(cornerRadius: 5))
                        Image(systemName: "arrow.right")
                            .font(.system(size: 10))
                            .foregroundStyle(.tertiary)
                        Text(engine.targetDisplayName(rule.targetId))
                            .font(.system(size: 11.5, weight: .medium))
                        if let rw = rule.targetModel, !rw.isEmpty {
                            Text("as \(rw)")
                                .font(.system(size: 11, design: .monospaced))
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button {
                            engine.deleteRoute(id: rule.id)
                        } label: {
                            Image(systemName: "xmark")
                                .font(.system(size: 10))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                    }
                    .padding(.vertical, 3)
                }
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
    }

    // MARK: - Live Traffic

    private var trafficCard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack {
                Label("Recent Requests", systemImage: "waveform.path.ecg")
                    .font(.system(size: 12.5, weight: .semibold))
                Text(String(engine.totalRequests))
                    .font(.system(size: 10.5, design: .monospaced))
                    .foregroundStyle(.secondary)
                    .padding(.horizontal, 6)
                    .padding(.vertical, 1)
                    .background(Color.secondary.opacity(0.12), in: Capsule())
                Spacer()
                if !engine.recentLogs.isEmpty {
                    Button("Clear") { engine.clearLogs() }
                        .buttonStyle(.plain)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                }
            }

            if engine.recentLogs.isEmpty {
                Text(engine.isRunning
                     ? "Listening for requests on \(engine.baseURL)…"
                     : "Start the proxy to serve Claude Code, OpenCode, Pi, or OpenAI/Anthropic clients.")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
            } else {
                VStack(spacing: 4) {
                    ForEach(engine.recentLogs.prefix(12)) { log in
                        HStack(spacing: 8) {
                            Text("\(log.statusCode)")
                                .font(.system(size: 10, weight: .bold, design: .monospaced))
                                .foregroundStyle((200..<300).contains(log.statusCode) ? .green : .orange)
                                .frame(width: 30, alignment: .leading)
                            let shownModel = log.resolvedModel.isEmpty ? log.requestedModel : log.resolvedModel
                            Text(shownModel)
                                .font(.system(size: 11, weight: .medium, design: .monospaced))
                                .lineLimit(1)
                                .help(log.requestedModel == shownModel ? shownModel : "Requested: \(log.requestedModel) → Resolved: \(shownModel)")
                            Image(systemName: "arrow.right")
                                .font(.system(size: 9))
                                .foregroundStyle(.tertiary)
                            Text(log.routeLabel)
                                .font(.system(size: 10.5))
                                .foregroundStyle(.secondary)
                                .lineLimit(1)
                                .truncationMode(.middle)
                            Spacer()
                            if let ttft = log.ttftMs {
                                Text("TTFT \(String(ttft))ms")
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                            }
                            if let inp = log.inputTokens, let out = log.outputTokens {
                                Text("\(String(inp))→\(String(out))t")
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .foregroundStyle(.secondary)
                            }
                            Text("\(String(log.durationMs)) ms")
                                .font(.system(size: 10, design: .monospaced))
                                .foregroundStyle(.tertiary)
                        }
                    }
                }
            }
        }
        .padding(14)
        .background(RoundedRectangle(cornerRadius: 12, style: .continuous).fill(Color(nsColor: .controlBackgroundColor)))
        .overlay(RoundedRectangle(cornerRadius: 12, style: .continuous).strokeBorder(Color.primary.opacity(0.08), lineWidth: 1))
    }

    // MARK: - Sheets

    private var addProviderSheet: some View {
        let isEditing = editingProviderId != nil
        return VStack(alignment: .leading, spacing: 12) {
            Text(isEditing ? "Edit Custom API Provider" : "Add Custom API Provider")
                .font(.system(size: 15, weight: .semibold))

            if !isEditing {
                HStack(spacing: 6) {
                    Text("Presets:")
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                    Button("DeepSeek") {
                        provName = "DeepSeek"
                        provProtocol = .openai
                        provBaseURL = "https://api.deepseek.com"
                        provDefaultModel = "deepseek-v4-pro"
                        provExtraModels = "deepseek-flash"
                    }
                    .controlSize(.mini)
                    Button("OpenRouter") {
                        provName = "OpenRouter"
                        provProtocol = .openai
                        provBaseURL = "https://openrouter.ai/api/v1"
                        provDefaultModel = "anthropic/claude-sonnet-4"
                        provExtraModels = ""
                    }
                    .controlSize(.mini)
                    Button("Anthropic API") {
                        provName = "Anthropic Custom"
                        provProtocol = .anthropic
                        provBaseURL = "https://api.anthropic.com"
                        provDefaultModel = "claude-opus-5-5"
                        provExtraModels = "claude-sonnet-5-5"
                    }
                    .controlSize(.mini)
                }
            }

            Form {
                TextField("Name", text: $provName)
                Picker("Protocol", selection: $provProtocol) {
                    ForEach(ProviderProtocol.allCases) { proto in
                        Text(proto.displayName).tag(proto)
                    }
                }
                TextField("Base URL", text: $provBaseURL)
                    .font(.system(size: 12, design: .monospaced))
                SecureField("API Key", text: $provAPIKey)
                TextField("Default Model", text: $provDefaultModel)
                    .font(.system(size: 12, design: .monospaced))
                TextField("Extra Models (comma-separated)", text: $provExtraModels, prompt: Text("e.g. claude-sonnet-5-5, claude-haiku-5-5"))
                    .font(.system(size: 12, design: .monospaced))
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Cancel") { activeSheet = nil }
                    .keyboardShortcut(.cancelAction)
                Button(isEditing ? "Save" : "Add") {
                    let parsedModels = provExtraModels
                        .components(separatedBy: CharacterSet(charactersIn: ",\n"))
                        .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
                        .filter { !$0.isEmpty }
                    let p = CustomAPIProvider(
                        id: editingProviderId ?? UUID().uuidString.lowercased(),
                        name: provName.trimmingCharacters(in: .whitespacesAndNewlines),
                        protocolKind: provProtocol,
                        baseURL: provBaseURL.trimmingCharacters(in: .whitespacesAndNewlines),
                        apiKey: provAPIKey.trimmingCharacters(in: .whitespacesAndNewlines),
                        defaultModel: provDefaultModel.trimmingCharacters(in: .whitespacesAndNewlines),
                        models: parsedModels,
                        enabled: isEditing ? provEnabled : true
                    )
                    if isEditing {
                        engine.updateProvider(p)
                    } else {
                        engine.addProvider(p)
                    }
                    activeSheet = nil
                }
                .buttonStyle(.borderedProminent)
                .disabled(provName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                          !isValidProviderURL(provBaseURL))
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 460)
    }

    private var addRouteSheet: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text("Add Model Route Rule")
                .font(.system(size: 15, weight: .semibold))
            Text("Route matching model prefixes (e.g. deepseek*, gpt-*, claude-opus*) to a specific upstream.")
                .font(.system(size: 11.5))
                .foregroundStyle(.secondary)

            Form {
                TextField("Model pattern (e.g. deepseek*)", text: $routePattern)
                    .font(.system(size: 12, design: .monospaced))
                Picker("Target", selection: $routeTargetId) {
                    if engine.config.antigravityEnabled {
                        Text("Antigravity Pool").tag(ProxyConfig.antigravityTargetId)
                    }
                    if engine.config.codexEnabled {
                        Text("Native Codex (ChatGPT)").tag(ProxyConfig.codexTargetId)
                    }
                    ForEach(engine.config.providers.filter(\.enabled)) { prov in
                        Text(prov.name).tag(prov.id)
                    }
                }
                TextField("Rewrite model (optional)", text: $routeRewriteModel)
                    .font(.system(size: 12, design: .monospaced))
            }
            .formStyle(.grouped)

            HStack {
                Spacer()
                Button("Cancel") { activeSheet = nil }
                    .keyboardShortcut(.cancelAction)
                Button("Add Rule") {
                    let rule = ModelRouteRule(
                        pattern: routePattern.trimmingCharacters(in: .whitespacesAndNewlines),
                        targetId: routeTargetId,
                        targetModel: routeRewriteModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : routeRewriteModel.trimmingCharacters(in: .whitespacesAndNewlines)
                    )
                    engine.addRoute(rule)
                    activeSheet = nil
                }
                .buttonStyle(.borderedProminent)
                .disabled(routePattern.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || routeTargetId.isEmpty)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(18)
        .frame(width: 420)
    }

    private var defaultEnabledRouteTargetId: String {
        if engine.config.antigravityEnabled { return ProxyConfig.antigravityTargetId }
        if engine.config.codexEnabled { return ProxyConfig.codexTargetId }
        return engine.config.providers.first(where: \.enabled)?.id ?? ""
    }

    private func isValidProviderURL(_ raw: String) -> Bool {
        CustomAPIProvider(name: "", baseURL: raw).isValidBaseURL
    }

    private func resetProviderForm() {
        editingProviderId = nil
        provName = ""
        provProtocol = .openai
        provBaseURL = ""
        provAPIKey = ""
        provDefaultModel = ""
        provExtraModels = ""
        provEnabled = true
    }

    private func beginEditProvider(_ prov: CustomAPIProvider) {
        editingProviderId = prov.id
        provName = prov.name
        provProtocol = prov.protocolKind
        provBaseURL = prov.baseURL
        provAPIKey = prov.apiKey
        provDefaultModel = prov.defaultModel
        let defLower = prov.defaultModel.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        provExtraModels = prov.models
            .filter { $0.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() != defLower }
            .joined(separator: ", ")
        provEnabled = prov.enabled
    }
}

// MARK: - Local Credentials, Offline 2FA (TOTP) & Isolated Browser Profile Sheet

private struct CodexVaultSheetView: View {
    let account: CodexAccount
    let existing: CodexLoginCredential?
    let hasProfileData: Bool
    let onSave: (CodexLoginCredential) -> Void
    let onDelete: () -> Void
    let onOpenBrowser: () -> Void
    let onReauthInBrowser: () -> Void

    @Environment(\.dismiss) private var dismiss
    private var email: String { account.displayEmail }
    @State private var password: String
    @State private var totpSecret: String
    @State private var emailCodeURL: String
    @State private var showPassword = false
    @State private var showSecret = false
    @State private var copiedTag: String? = nil

    init(
        account: CodexAccount,
        existing: CodexLoginCredential?,
        hasProfileData: Bool,
        onSave: @escaping (CodexLoginCredential) -> Void,
        onDelete: @escaping () -> Void,
        onOpenBrowser: @escaping () -> Void,
        onReauthInBrowser: @escaping () -> Void
    ) {
        self.account = account
        self.existing = existing
        self.hasProfileData = hasProfileData
        self.onSave = onSave
        self.onDelete = onDelete
        self.onOpenBrowser = onOpenBrowser
        self.onReauthInBrowser = onReauthInBrowser
        _password = State(initialValue: existing?.password ?? "")
        _totpSecret = State(initialValue: existing?.totpSecret ?? "")
        _emailCodeURL = State(initialValue: existing?.emailCodeURL ?? "")
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            HStack {
                VStack(alignment: .leading, spacing: 2) {
                    Label("Local Account Vault & Dedicated Browser", systemImage: "lock.shield.fill")
                        .font(.system(size: 14, weight: .semibold))
                    Text("Stored strictly locally (0600/0700 in Application Support) · never exported or pushed to git.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                Button("Done") { dismiss() }
                    .keyboardShortcut(.cancelAction)
            }

            // Dedicated Isolated Chrome Profile section
            HStack(spacing: 10) {
                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Image(systemName: "globe")
                            .foregroundStyle(hasProfileData ? .green : .secondary)
                        Text(hasProfileData ? "Chrome Profile Data Found (Login Unverified)" : "Dedicated Chrome Profile")
                            .font(.system(size: 12, weight: .semibold))
                    }
                    Text("Sign in once in this isolated Chrome profile to preserve trusted-device cookies (oai-did) and web session without touching your main Chrome.")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }
                Spacer()
                VStack(alignment: .trailing, spacing: 5) {
                    Button {
                        onOpenBrowser()
                    } label: {
                        Label("Open chatgpt.com", systemImage: "arrow.up.right.square")
                    }
                    .buttonStyle(.borderedProminent)
                    .tint(.green)
                    .controlSize(.small)

                    Button {
                        dismiss()
                        onReauthInBrowser()
                    } label: {
                        Label("Re-Sign In OAuth", systemImage: "arrow.triangle.2.circlepath")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
            }
            .padding(10)
            .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.green.opacity(0.07)))
            .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.green.opacity(0.22), lineWidth: 1))

            // Live Offline TOTP 2FA Generator
            if !totpSecret.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                TimelineView(.periodic(from: .now, by: 1.0)) { context in
                    if let totp = TOTPGenerator.generate(secretBase32: totpSecret, now: context.date) {
                        HStack(spacing: 12) {
                            VStack(alignment: .leading, spacing: 2) {
                                Text("OFFLINE 2FA CODE (TOTP)")
                                    .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                    .foregroundStyle(.secondary)
                                HStack(spacing: 8) {
                                    Text("\(totp.code.prefix(3)) \(totp.code.suffix(3))")
                                        .font(.system(size: 22, weight: .bold, design: .monospaced))
                                        .foregroundStyle(.primary)
                                    Text("\(totp.secondsRemaining)s")
                                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                                        .foregroundStyle(totp.secondsRemaining <= 5 ? .orange : .secondary)
                                        .padding(.horizontal, 6)
                                        .padding(.vertical, 2)
                                        .background(Color.primary.opacity(0.06), in: Capsule())
                                }
                            }
                            Spacer()
                            Button {
                                copyValue(totp.code, tag: "2fa")
                            } label: {
                                Label(copiedTag == "2fa" ? "Copied" : "Copy 2FA", systemImage: copiedTag == "2fa" ? "checkmark" : "doc.on.doc")
                            }
                            .buttonStyle(.borderedProminent)
                            .controlSize(.small)
                        }
                        .padding(10)
                        .background(RoundedRectangle(cornerRadius: 8, style: .continuous).fill(Color.indigo.opacity(0.08)))
                        .overlay(RoundedRectangle(cornerRadius: 8, style: .continuous).strokeBorder(Color.indigo.opacity(0.22), lineWidth: 1))
                    }
                }
            }

            // Editable Credential Fields with 1-click Copy
            VStack(alignment: .leading, spacing: 8) {
                HStack(spacing: 6) {
                    Text("Email")
                        .font(.system(size: 11, weight: .medium))
                        .frame(width: 78, alignment: .leading)
                    Text(email)
                        .font(.system(size: 11, design: .monospaced))
                        .textSelection(.enabled)
                        .frame(maxWidth: .infinity, alignment: .leading)
                    Button(copiedTag == "email" ? "Copied" : "Copy") {
                        copyValue(email, tag: "email")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }

                HStack(spacing: 6) {
                    Text("Password")
                        .font(.system(size: 11, weight: .medium))
                        .frame(width: 78, alignment: .leading)
                    if showPassword {
                        TextField("ChatGPT password", text: $password)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11, design: .monospaced))
                    } else {
                        SecureField("ChatGPT password", text: $password)
                            .textFieldStyle(.roundedBorder)
                            .font(.system(size: 11, design: .monospaced))
                    }
                    Button {
                        showPassword.toggle()
                    } label: {
                        Image(systemName: showPassword ? "eye.slash" : "eye")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    Button(copiedTag == "pass" ? "Copied" : "Copy") {
                        copyValue(password, tag: "pass")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(password.isEmpty)
                }

                HStack(spacing: 6) {
                    Text("2FA Secret")
                        .font(.system(size: 11, weight: .medium))
                        .frame(width: 78, alignment: .leading)
                    Group {
                        if showSecret { TextField("Base32 TOTP secret", text: $totpSecret) }
                        else { SecureField("Base32 TOTP secret", text: $totpSecret) }
                    }
                    .textFieldStyle(.roundedBorder)
                    .font(.system(size: 11, design: .monospaced))
                    Button { showSecret.toggle() } label: {
                        Image(systemName: showSecret ? "eye.slash" : "eye")
                    }
                    .controlSize(.small)
                    .help(showSecret ? "Hide seed" : "Reveal seed")
                    Button(copiedTag == "secret" ? "Copied" : "Copy") {
                        copyValue(totpSecret, tag: "secret")
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(totpSecret.isEmpty)
                }

                HStack(spacing: 6) {
                    Text("Mail Code")
                        .font(.system(size: 11, weight: .medium))
                        .frame(width: 78, alignment: .leading)
                    TextField("Optional mail code URL", text: $emailCodeURL)
                        .textFieldStyle(.roundedBorder)
                        .font(.system(size: 11, design: .monospaced))
                    if let url = URL(string: emailCodeURL.trimmingCharacters(in: .whitespacesAndNewlines)),
                       ["https", "http"].contains(url.scheme?.lowercased() ?? ""),
                       url.host?.isEmpty == false, url.user == nil, url.password == nil {
                        Button("Open") {
                            NSWorkspace.shared.open(url)
                        }
                        .buttonStyle(.bordered)
                        .controlSize(.small)
                    }
                }
            }

            HStack {
                if existing != nil {
                    Button("Delete Vault Entry", role: .destructive) {
                        onDelete()
                        dismiss()
                    }
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                }
                Spacer()
                Button("Save Locally") {
                    let cred = CodexLoginCredential(
                        email: account.auth.email ?? "",
                        password: password,
                        totpSecret: totpSecret,
                        emailCodeURL: emailCodeURL,
                        accountId: account.id
                    )
                    onSave(cred)
                    dismiss()
                }
                .buttonStyle(.borderedProminent)
                .disabled(email.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty || password.isEmpty)
            }
        }
        .padding(18)
        .frame(width: 520)
        .onDisappear { password = ""; totpSecret = ""; emailCodeURL = "" }
    }

    private func copyValue(_ value: String, tag: String) {
        guard NSPasteboard.general.copyConcealed(value) else { copiedTag = nil; NSSound.beep(); return }
        copiedTag = tag
        DispatchQueue.main.asyncAfter(deadline: .now() + 1.5) {
            if copiedTag == tag { copiedTag = nil }
        }
    }
}
