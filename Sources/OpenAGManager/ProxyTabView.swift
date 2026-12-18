import SwiftUI
import OpenAGCore

struct ProxyTabView: View {
    @ObservedObject var engine: ProxyEngine
    @ObservedObject var accounts: AccountsEngine

    @State private var portText: String = ""
    @State private var showAddProvider = false
    @State private var showAddRoute = false
    @State private var codexAccountToDelete: CodexAccount? = nil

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

    private let antigravityModels: [(id: String, label: String)] = [
        ("ag/claude-sonnet-5-5", "Claude Sonnet 5.5"),
        ("ag/claude-opus-5-5", "Claude Opus 5.5"),
        ("gemini-4-neon", "Gemini 4 Neon"),
        ("gemini-4-carbon", "Gemini 4 Carbon"),
        ("gemini-4-hydrogen", "Gemini 4 Hydrogen"),
        ("gemini-3-flash", "Gemini 3 Flash")
    ]

    private var codexPickerModels: [CatalogModel] {
        var list = engine.codexPickerModels
        let current = engine.config.defaultCodexModel.trimmingCharacters(in: .whitespacesAndNewlines)
        if !current.isEmpty, !list.contains(where: { $0.id.lowercased() == current.lowercased() }) {
            list.append(CatalogModel(id: current, name: current, providerLabel: "Codex"))
        }
        return list
    }

    var body: some View {
        VStack(spacing: 0) {
            statusToolbar
            Divider()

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
        }
        .onAppear {
            portText = String(engine.config.port)
            engine.refreshClientStatuses()
            Task { await engine.refreshCodexQuotasIfStale() }
        }
        .onChange(of: engine.config.port) { newPort in
            portText = String(newPort)
        }
        .sheet(isPresented: $showAddProvider) {
            addProviderSheet
        }
        .sheet(isPresented: $showAddRoute) {
            addRouteSheet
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
                    .onSubmit {
                        if let p = Int(portText) {
                            engine.updatePort(p)
                            portText = String(engine.config.port)
                        }
                    }
            }

            Button {
                if engine.isRunning {
                    engine.stopServer()
                } else {
                    if let p = Int(portText.trimmingCharacters(in: .whitespaces)), p != engine.config.port {
                        engine.updatePort(p)
                    }
                    portText = String(engine.config.port)
                    engine.startServer()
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
                    resetProviderForm()
                    showAddProvider = true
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
                        Text("\(healthyAccounts.count) ready")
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
                    Text("Auto-rotates non-trial Pro accounts & fails over on 429/403")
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
                        Text("\(prov.normalizedBaseURL)\(prov.allConfiguredModels.isEmpty ? "" : " · \(prov.allConfiguredModels.joined(separator: ", "))")")
                            .font(.system(size: 10.5, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.middle)
                    }

                    Spacer()

                    Button {
                        beginEditProvider(prov)
                        showAddProvider = true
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
        let nowSec = Int64(Date().timeIntervalSince1970)
        let totalCount = engine.codexAccounts.count
        let readyCount = engine.codexAccounts.filter { $0.isHealthyForUse(now: nowSec) }.count
        let pausedCount = engine.codexAccounts.filter(\.disabled).count

        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 10) {
                ZStack {
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(Color.green.opacity(engine.config.codexEnabled ? 0.14 : 0.06))
                        .frame(width: 30, height: 30)
                    Image(systemName: "cpu.fill")
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(engine.config.codexEnabled ? .green : .secondary)
                }

                VStack(alignment: .leading, spacing: 2) {
                    HStack(spacing: 6) {
                        Text("Native Codex (ChatGPT)")
                            .font(.system(size: 12.5, weight: .semibold))
                            .foregroundStyle(engine.config.codexEnabled ? .primary : .secondary)
                        if totalCount > 0 {
                            let badgeText = totalCount == 1
                                ? (readyCount == 1 ? "1 ready" : "0/1 ready")
                                : "\(readyCount)/\(totalCount) ready"
                            Text(badgeText)
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(readyCount > 0 ? .green : .orange)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background((readyCount > 0 ? Color.green : Color.orange).opacity(0.14), in: Capsule())
                        } else {
                            Text("No accounts")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Color.orange.opacity(0.14), in: Capsule())
                        }
                        if pausedCount > 0 {
                            Text("\(pausedCount) paused")
                                .font(.system(size: 10, weight: .medium, design: .monospaced))
                                .foregroundStyle(.orange)
                                .padding(.horizontal, 6)
                                .padding(.vertical, 1.5)
                                .background(Color.orange.opacity(0.12), in: Capsule())
                        }
                        if engine.config.codexEnabled && engine.config.defaultTargetId == ProxyConfig.codexTargetId {
                            Text("DEFAULT")
                                .font(.system(size: 9.5, weight: .bold, design: .monospaced))
                                .foregroundStyle(.indigo)
                                .padding(.horizontal, 5)
                                .padding(.vertical, 1.5)
                                .background(Color.indigo.opacity(0.14), in: Capsule())
                        }
                    }
                    Text(totalCount > 1
                         ? "Auto-rotates ChatGPT accounts on rate limits · direct Responses API"
                         : "Direct ChatGPT Responses API · add a 2nd account for automatic failover")
                        .font(.system(size: 10.5))
                        .foregroundStyle(.secondary)
                }

                Spacer()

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
                .frame(width: 132)
                .disabled(!engine.config.codexEnabled)

                Button {
                    engine.signInCodexAccount(openBrowser: true)
                } label: {
                    Label("Add", systemImage: "person.badge.plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(engine.isSigningInCodex)
                .help("Sign in another ChatGPT Plus/Pro account via browser OAuth (never overwrites ~/.codex/auth.json)")

                Button {
                    engine.reloadCodexAuth()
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
                .disabled(engine.isRefreshingCodexQuotas)
                .help("Import ~/.codex/auth.json, refresh 5h/7d quotas & sync Codex models")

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
                        codexAccountRow(acc, nowSec: nowSec)
                    }
                }
                .padding(.top, 2)
            }
        }
        .padding(10)
        .background(RoundedRectangle(cornerRadius: 9, style: .continuous).fill(Color.primary.opacity(0.03)))
    }

    private func codexAccountRow(_ acc: CodexAccount, nowSec: Int64) -> some View {
        let isActive = (acc.id == engine.activeCodexAccountId)
        let healthy = acc.isHealthyForUse(now: nowSec)
        let exhausted = acc.isInCooldown(now: nowSec) || acc.isQuotaExhausted(now: nowSec)
        let dotColor: Color = acc.disabled ? .secondary.opacity(0.45) : (exhausted ? .orange : (isActive ? .green : .teal.opacity(0.75)))
        let plan = acc.normalizedPlan
        let planColor: Color = plan == "PRO" ? .purple : (plan == "PLUS" ? .green : .secondary)
        let p5 = acc.quota?.primaryRemainingPercent(now: nowSec)
        let p7 = acc.quota?.secondaryRemainingPercent(now: nowSec)
        let resetText: String = {
            guard exhausted else { return "" }
            if let r = acc.nextResetAt(now: nowSec) {
                return "Limit · \(formatCodexReset(r, now: nowSec))"
            }
            return "Limit reached"
        }()
        let rowFill: Color = (isActive && !acc.disabled)
            ? Color.green.opacity(0.06)
            : Color(nsColor: .controlBackgroundColor).opacity(0.65)
        let rowStroke: Color = (isActive && !acc.disabled)
            ? Color.green.opacity(0.22)
            : Color.primary.opacity(0.06)

        return HStack(spacing: 8) {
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

            if isActive && !acc.disabled {
                Text("ACTIVE")
                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(.green)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.green.opacity(0.14), in: Capsule())
            } else if acc.disabled {
                Text("PAUSED")
                    .font(.system(size: 8.5, weight: .bold, design: .monospaced))
                    .foregroundStyle(.orange)
                    .padding(.horizontal, 5)
                    .padding(.vertical, 1)
                    .background(Color.orange.opacity(0.14), in: Capsule())
            }

            Spacer()

            codexAccountQuotaBadges(p5: p5, p7: p7, exhausted: exhausted, resetText: resetText, healthy: healthy)
            codexAccountMenu(acc, isActive: isActive)
        }
        .padding(.horizontal, 9)
        .padding(.vertical, 5.5)
        .background(RoundedRectangle(cornerRadius: 7, style: .continuous).fill(rowFill))
        .overlay(RoundedRectangle(cornerRadius: 7, style: .continuous).strokeBorder(rowStroke, lineWidth: 1))
        .opacity(acc.disabled ? 0.65 : 1.0)
    }

    @ViewBuilder
    private func codexAccountQuotaBadges(p5: Int?, p7: Int?, exhausted: Bool, resetText: String, healthy: Bool) -> some View {
        if exhausted {
            Text(resetText)
                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                .foregroundStyle(.orange)
                .padding(.horizontal, 6)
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
            }
        }
        if p5 == nil && p7 == nil && !exhausted {
            Text(healthy ? "ready" : "error")
                .font(.system(size: 10, design: .monospaced))
                .foregroundStyle(healthy ? Color.secondary : Color.orange)
        }
    }

    private func codexAccountMenu(_ acc: CodexAccount, isActive: Bool) -> some View {
        Menu {
            if !isActive && !acc.disabled {
                Button {
                    engine.setActiveCodexAccount(id: acc.id)
                } label: {
                    Label("Use Now (Set Active)", systemImage: "checkmark.circle")
                }
            }
            Button {
                Task { await engine.refreshCodexQuota(for: acc.id) }
            } label: {
                Label("Refresh Quota", systemImage: "arrow.clockwise")
            }
            Button {
                engine.toggleCodexAccountDisabled(id: acc.id)
            } label: {
                Label(acc.disabled ? "Resume in Pool" : "Pause in Pool", systemImage: acc.disabled ? "play.circle" : "pause.circle")
            }
            Divider()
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
                    showAddRoute = true
                } label: {
                    Label("Add Rule", systemImage: "plus")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(defaultEnabledRouteTargetId.isEmpty)
            }

            if engine.config.modelRoutes.isEmpty {
                Text("All models route to the default upstream (\(engine.targetDisplayName(engine.config.defaultTargetId))). Add rules to route prefixes like deepseek* or gpt-* to a specific provider.")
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
                                .foregroundStyle(log.statusCode < 300 ? .green : .orange)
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
                Button("Cancel") { showAddProvider = false }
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
                    showAddProvider = false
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
                Button("Cancel") { showAddRoute = false }
                    .keyboardShortcut(.cancelAction)
                Button("Add Rule") {
                    let rule = ModelRouteRule(
                        pattern: routePattern.trimmingCharacters(in: .whitespacesAndNewlines),
                        targetId: routeTargetId,
                        targetModel: routeRewriteModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? nil : routeRewriteModel.trimmingCharacters(in: .whitespacesAndNewlines)
                    )
                    engine.addRoute(rule)
                    showAddRoute = false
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
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let comps = URLComponents(string: trimmed),
              let scheme = comps.scheme?.lowercased(),
              (scheme == "http" || scheme == "https"),
              let host = comps.host, !host.isEmpty else {
            return false
        }
        return true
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
