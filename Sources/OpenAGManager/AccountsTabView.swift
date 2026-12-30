import SwiftUI
import AppKit
import UniformTypeIdentifiers
import OpenAGCore

struct AccountsTabView: View {
    @ObservedObject var engine: AccountsEngine
    @State private var showTokenSheet = false
    @State private var tokenInput = ""
    @State private var revealToken = false
    @State private var accountToDelete: ManagedAccount?

    var body: some View {
        VStack(spacing: 0) {
            toolbarRow
            Divider()

            if engine.isSigningIn {
                oauthWaitingBanner
                Divider()
            }

            if engine.accounts.isEmpty {
                emptyState
            } else {
                ScrollView {
                    VStack(spacing: 12) {
                        let hasMultipleAccounts = engine.accounts.count > 1
                        let hasAnyDisabled = engine.accounts.contains(where: \.isDisabled)
                        ForEach(engine.accounts) { account in
                            AccountCardView(
                                account: account,
                                transientRefreshError: engine.transientRefreshErrors[account.id],
                                isActiveCLI: engine.isActiveInCLI(account),
                                isRefreshing: engine.refreshingIds.contains(account.id),
                                isWarmingUp: engine.warmingUpIds.contains(account.id),
                                isVerifying: engine.verifyingIds.contains(account.id),
                                isSwitching: engine.isSwitchingId == account.id,
                                anyBusy: engine.isSwitchingId != nil,
                                showExclusiveActions: hasMultipleAccounts,
                                showEnableAllAction: hasAnyDisabled,
                                onUseInCLI: { Task { await engine.switchToCLI(accountId: account.id) } },
                                onWarmUp: { scope in Task { await engine.warmUpAccount(for: account.id, scope: scope) } },
                                onRefresh: { Task { await engine.refreshQuota(for: account.id) } },
                                onToggleDisabled: { Task { await engine.toggleAccountDisabled(id: account.id) } },
                                onUseOnlyThis: { Task { await engine.useOnlyAccount(id: account.id) } },
                                onEnableAll: { Task { await engine.enableAllAccounts() } },
                                onCopyRefreshToken: {
                                    if !NSPasteboard.general.copyConcealed(account.token.refreshToken) {
                                        engine.logWarning("Could not copy refresh token")
                                    }
                                },
                                onOpenVerification: {
                                    Task { await engine.handleFreshVerification(for: account.id, openInBrowser: true) }
                                },
                                onCopyVerification: {
                                    Task { await engine.handleFreshVerification(for: account.id, openInBrowser: false) }
                                },
                                onDelete: { accountToDelete = account }
                            )
                        }
                    }
                    .padding(16)
                }
            }
        }
        .onAppear {
            Task { await engine.refreshAllQuotasIfStale(reason: "accounts view") }
        }
        .sheet(isPresented: $showTokenSheet, onDismiss: {
            tokenInput = ""
            revealToken = false
        }) {
            importTokenSheet
        }
        .alert(
            "Remove account?",
            isPresented: Binding(
                get: { accountToDelete != nil },
                set: { if !$0 { accountToDelete = nil } }
            ),
            presenting: accountToDelete
        ) { acc in
            Button("Remove", role: .destructive) {
                Task { await engine.deleteAccount(id: acc.id) }
                accountToDelete = nil
            }
            Button("Cancel", role: .cancel) {
                accountToDelete = nil
            }
        } message: { acc in
            Text("Removes \(acc.email) from Open AGManager. Your Google account is not affected.")
        }
    }

    // MARK: - Sub-toolbar

    private var toolbarRow: some View {
        HStack(spacing: 8) {
            HStack(spacing: 6) {
                Circle()
                    .fill(engine.activeCLIAccount != nil ? Color.green : Color.secondary.opacity(0.4))
                    .frame(width: 7, height: 7)
                if let active = engine.activeCLIAccount {
                    Text("CLI:")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                    Text(active.email)
                        .font(.system(size: 11.5, weight: .medium, design: .monospaced))
                        .lineLimit(1)
                        .truncationMode(.middle)
                } else {
                    Text("CLI account not linked")
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }

                Button {
                    engine.toggleAutoRotateWrapper()
                } label: {
                    HStack(spacing: 4) {
                        Image(systemName: "arrow.triangle.2.circlepath")
                            .font(.system(size: 9.5, weight: .semibold))
                        Text(engine.isAutoRotateWrapperInstalled ? "Auto-Rotate" : "Auto-Rotate Off")
                            .font(.system(size: 10, weight: .semibold))
                    }
                    .foregroundStyle(engine.isAutoRotateWrapperInstalled ? Color.green : .secondary)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(
                        (engine.isAutoRotateWrapperInstalled ? Color.green.opacity(0.14) : Color.secondary.opacity(0.12)),
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
                .fixedSize()
                .disabled(engine.checkingWrapper)
                .help(engine.isAutoRotateWrapperInstalled
                    ? "agy PTY Auto-Rotate wrapper is active in ~/.zshrc — automatically rotates accounts and resumes sessions in the same terminal on quota exhaustion or tray switch. Click to uninstall."
                    : "Enable agy PTY Auto-Rotate wrapper in ~/.zshrc & ~/.local/bin/agy-auto so agy automatically switches accounts and resumes in-place when quota runs out.")
            }

            Spacer()

            Button {
                Task { await engine.smartRotateCLI() }
            } label: {
                HStack(spacing: 5) {
                    if engine.isSwitchingId != nil {
                        ProgressView().controlSize(.small).scaleEffect(0.7)
                    } else {
                        Image(systemName: "sparkles")
                    }
                    Text("Smart Rotate")
                }
            }
            .buttonStyle(.borderedProminent)
            .tint(.indigo)
            .controlSize(.small)
            .help("Auto-pick best healthy account by subscription tier and remaining quota")
            .disabled(engine.accounts.isEmpty || engine.isSwitchingId != nil || engine.isRefreshingAll || engine.isWarmingUpAll)

            Button {
                Task { await engine.warmUpAllAccounts() }
            } label: {
                HStack(spacing: 5) {
                    if engine.isWarmingUpAll {
                        ProgressView().controlSize(.small).scaleEffect(0.7)
                    } else {
                        Image(systemName: "flame.fill")
                            .foregroundStyle(.orange)
                    }
                    Text("Warm Up All")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Warm up 5h quota windows for all eligible accounts with a minimal 'hi' ping")
            .disabled(engine.accounts.isEmpty || engine.isWarmingUpAll || engine.isRefreshingAll || !engine.warmingUpIds.isEmpty)

            Button {
                Task { await engine.refreshAllQuotas() }
            } label: {
                HStack(spacing: 5) {
                    if engine.isRefreshingAll {
                        ProgressView().controlSize(.small).scaleEffect(0.7)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                    Text("Refresh")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .help("Refresh quotas for all accounts")
            .disabled(engine.accounts.isEmpty || engine.isRefreshingAll || engine.isWarmingUpAll)

            Menu {
                Button {
                    Task { await engine.startOAuthSignIn(openBrowser: true) }
                } label: {
                    Label("Sign in with Google (Browser)…", systemImage: "globe")
                }
                .disabled(engine.isSigningIn)

                Button {
                    Task { await engine.startOAuthSignIn(openBrowser: false) }
                } label: {
                    Label("Sign in with Google (Copy Link)", systemImage: "doc.on.doc")
                }
                .disabled(engine.isSigningIn)

                Button {
                    tokenInput = ""
                    showTokenSheet = true
                } label: {
                    Label("Import Refresh Token…", systemImage: "key.fill")
                }

                Divider()

                Button {
                    importAccountsFromFile()
                } label: {
                    Label("Import Accounts File…", systemImage: "doc.badge.plus")
                }

                Button {
                    if let str = NSPasteboard.general.string(forType: .string), !str.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        Task { await engine.importAccountsBatch(from: Data(str.utf8), sourceLabel: "clipboard") }
                    } else {
                        engine.logWarning("Clipboard is empty — copy exported accounts JSON or refresh tokens first")
                    }
                } label: {
                    Label("Import Accounts from Clipboard", systemImage: "doc.on.clipboard")
                }

                Button {
                    Task { await engine.importFromAntigravityTools() }
                } label: {
                    Label("Import from Antigravity Tools", systemImage: "square.and.arrow.down")
                }

                Button {
                    Task { await engine.captureCurrentCLIAccount() }
                } label: {
                    Label("Capture Active CLI Account", systemImage: "terminal")
                }
            } label: {
                Label("Add Account", systemImage: "plus")
            }
            .menuStyle(.borderedButton)
            .controlSize(.small)
            .fixedSize()

            Menu {
                Button {
                    exportAccountsToFile()
                } label: {
                    Label("Export All to JSON File…", systemImage: "square.and.arrow.up")
                }

                Button {
                    Task { await engine.copyAccountsExportJSON() }
                } label: {
                    Label("Copy All Accounts (JSON)", systemImage: "doc.on.doc")
                }
            } label: {
                Image(systemName: "square.and.arrow.up")
            }
            .menuStyle(.borderedButton)
            .menuIndicator(.hidden)
            .controlSize(.small)
            .fixedSize()
            .disabled(engine.accounts.isEmpty)
            .help("Export all agy accounts (no API keys) for quick batch sign-in on another device")
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 9)
        .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))
    }

    private func exportAccountsToFile() {
        let panel = NSSavePanel()
        panel.title = "Export Antigravity Accounts"
        panel.message = "Exports only agy Google accounts (refresh tokens, no API keys) with 0600 permissions."
        panel.allowedContentTypes = [.json]
        let df = DateFormatter()
        df.dateFormat = "yyyy-MM-dd"
        panel.nameFieldStringValue = "open-agmanager-accounts-\(df.string(from: Date())).json"
        if panel.runModal() == .OK, let url = panel.url {
            Task { await engine.exportAccountsToFile(url) }
        }
    }

    private func importAccountsFromFile() {
        let panel = NSOpenPanel()
        panel.title = "Import Antigravity Accounts"
        panel.message = "Select an exported open-ag-accounts JSON file (or accounts.json / refresh tokens list)."
        panel.canChooseFiles = true
        panel.canChooseDirectories = false
        panel.allowsMultipleSelection = false
        panel.allowedContentTypes = [.json, .plainText]
        if panel.runModal() == .OK, let url = panel.url {
            Task {
                do {
                    let data = try await Task.detached { try Data(contentsOf: url) }.value
                    await engine.importAccountsBatch(from: data, sourceLabel: url.lastPathComponent)
                } catch {
                    engine.logWarning("Could not read \(url.lastPathComponent): \(error.localizedDescription)")
                }
            }
        }
    }

    private var oauthWaitingBanner: some View {
        HStack(spacing: 10) {
            ProgressView()
                .controlSize(.small)
                .scaleEffect(0.75)

            VStack(alignment: .leading, spacing: 1) {
                Text(engine.pendingOAuthCopyOnly
                     ? "Sign-in link copied to clipboard"
                     : "Waiting for Google sign-in…")
                    .font(.system(size: 11.5, weight: .semibold))
                Text(engine.pendingOAuthCopyOnly
                     ? "Paste the URL into any browser or profile to complete OAuth login."
                     : "Complete sign-in in your browser; the app is listening on localhost.")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            if engine.pendingOAuthURL != nil {
                Button {
                    engine.copyPendingOAuthURL()
                } label: {
                    Label("Copy Link", systemImage: "doc.on.doc")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
            }

            Button("Cancel") {
                engine.cancelOAuthSignIn()
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .tint(.orange)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 8)
        .background(Color.accentColor.opacity(0.08))
    }

    // MARK: - Empty State

    private var emptyState: some View {
        VStack(spacing: 12) {
            Image(systemName: "person.crop.circle.badge.plus")
                .font(.system(size: 36))
                .foregroundStyle(.secondary)
            Text("No accounts added yet")
                .font(.system(size: 14, weight: .semibold))
            Text("Sign in with Google, import from Antigravity Tools, or capture your active agy CLI session.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)
                .multilineTextAlignment(.center)
                .frame(maxWidth: 360)

            HStack(spacing: 8) {
                Button {
                    Task { await engine.startOAuthSignIn() }
                } label: {
                    Label("Sign in with Google", systemImage: "globe")
                }
                .buttonStyle(.borderedProminent)
                .disabled(engine.isSigningIn)

                Button {
                    Task { await engine.importFromAntigravityTools() }
                } label: {
                    Label("Import Antigravity Tools", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.bordered)
            }
            .padding(.top, 4)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    // MARK: - Import Refresh Token Sheet

    private var importTokenSheet: some View {
        VStack(alignment: .leading, spacing: 14) {
            Text("Import Refresh Token")
                .font(.system(size: 15, weight: .semibold))
            Text("Paste a Google OAuth refresh_token (starts with 1//). The app will verify it, fetch account info and current quotas.")
                .font(.system(size: 12))
                .foregroundStyle(.secondary)

            HStack {
                Group {
                    if revealToken { TextField("1//0g...", text: $tokenInput) }
                    else { SecureField("1//0g...", text: $tokenInput) }
                }
                .textFieldStyle(.roundedBorder)
                .font(.system(size: 12, design: .monospaced))
                Button { revealToken.toggle() } label: {
                    Image(systemName: revealToken ? "eye.slash" : "eye")
                }
                .help(revealToken ? "Hide token" : "Reveal token")
            }

            HStack {
                Spacer()
                Button("Cancel") {
                    showTokenSheet = false
                }
                .keyboardShortcut(.cancelAction)

                Button("Import") {
                    let rt = tokenInput
                    showTokenSheet = false
                    Task { await engine.addByRefreshToken(rt) }
                }
                .buttonStyle(.borderedProminent)
                .disabled(tokenInput.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty)
                .keyboardShortcut(.defaultAction)
            }
        }
        .padding(20)
        .frame(width: 420)
    }
}

// MARK: - Account Card

struct AccountCardView: View {
    let account: ManagedAccount
    var transientRefreshError: String? = nil
    let isActiveCLI: Bool
    let isRefreshing: Bool
    let isWarmingUp: Bool
    let isVerifying: Bool
    let isSwitching: Bool
    let anyBusy: Bool
    let showExclusiveActions: Bool
    let showEnableAllAction: Bool
    let onUseInCLI: () -> Void
    let onWarmUp: (GoogleAPIClient.WarmUpScope) -> Void
    let onRefresh: () -> Void
    let onToggleDisabled: () -> Void
    let onUseOnlyThis: () -> Void
    let onEnableAll: () -> Void
    let onCopyRefreshToken: () -> Void
    let onOpenVerification: () -> Void
    let onCopyVerification: () -> Void
    let onDelete: () -> Void

    private var verificationBusy: Bool { isRefreshing || isWarmingUp || isVerifying }
    @State private var showAllModels = false

    private let columns = [
        GridItem(.flexible(), spacing: 12),
        GridItem(.flexible(), spacing: 12)
    ]

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            headerRow
            if account.quota?.needsVerification == true {
                verificationBanner
                    .opacity(account.isDisabled ? 0.6 : 1.0)
            }
            quotaContent
                .opacity(account.isDisabled ? 0.5 : 1.0)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor).opacity(account.isDisabled ? 0.65 : 1.0))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(
                    isActiveCLI ? Color.green.opacity(0.45) : (account.isDisabled ? Color.secondary.opacity(0.18) : Color.primary.opacity(0.08)),
                    lineWidth: isActiveCLI ? 1.25 : 1
                )
        )
    }

    private var headerRow: some View {
        HStack(spacing: 10) {
            ZStack {
                Circle()
                    .fill((account.isDisabled ? Color.secondary : avatarTint).opacity(0.16))
                    .frame(width: 32, height: 32)
                Text(String(account.email.prefix(1)).uppercased())
                    .font(.system(size: 13, weight: .semibold))
                    .foregroundStyle(account.isDisabled ? .secondary : avatarTint)
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack(spacing: 6) {
                    Text(account.email)
                        .font(.system(size: 13, weight: .semibold))
                        .foregroundStyle(account.isDisabled ? .secondary : .primary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)

                    if let badge = account.tierBadgeText {
                        Text(badge)
                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                            .foregroundStyle(account.isDisabled ? .secondary : tierColor)
                            .padding(.horizontal, 6)
                            .padding(.vertical, 2)
                            .background((account.isDisabled ? Color.secondary : tierColor).opacity(0.14), in: Capsule())
                    }

                    if account.isDisabled {
                        Label("Paused", systemImage: "pause.circle.fill")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.orange)
                            .padding(.horizontal, 6.5)
                            .padding(.vertical, 2)
                            .background(Color.orange.opacity(0.14), in: Capsule())
                            .help("Excluded from Proxy pool, Smart Rotate, and Warm Up All")
                    }

                    if isActiveCLI {
                        Label("Active in CLI", systemImage: "checkmark.circle.fill")
                            .font(.system(size: 10.5, weight: .semibold))
                            .foregroundStyle(.green)
                            .padding(.horizontal, 7)
                            .padding(.vertical, 2)
                            .background(Color.green.opacity(0.14), in: Capsule())
                    }
                }

                if let updated = account.quota?.lastUpdated, updated > 0 {
                    TimelineView(.periodic(from: .now, by: 1)) { ctx in
                        Text("Updated \(QuotaFormatting.formatRelativeUpdated(updated, now: ctx.date))")
                            .font(.system(size: 10.5))
                            .foregroundStyle(.tertiary)
                            .monospacedDigit()
                    }
                }
            }

            Spacer()

            HStack(spacing: 6) {
                if !isActiveCLI {
                    Button(action: onUseInCLI) {
                        if isSwitching {
                            ProgressView().controlSize(.small).scaleEffect(0.65)
                        } else {
                            Text("Use in CLI")
                        }
                    }
                    .buttonStyle(.borderedProminent)
                    .controlSize(.small)
                    .disabled(anyBusy || verificationBusy)
                }

                Button {
                    onWarmUp(.all)
                } label: {
                    if isWarmingUp {
                        ProgressView().controlSize(.small).scaleEffect(0.65)
                    } else {
                        Image(systemName: "flame.fill")
                            .foregroundStyle(.orange)
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Warm up 5h quota window(s) with a minimal 'hi' ping (cheapest model)")
                .disabled(isWarmingUp || isRefreshing || account.quota?.needsVerification == true || account.quota?.isForbidden == true)

                Button(action: onRefresh) {
                    if isRefreshing {
                        ProgressView().controlSize(.small).scaleEffect(0.65)
                    } else {
                        Image(systemName: "arrow.clockwise")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .help("Refresh quota")
                .disabled(isRefreshing || isWarmingUp)

                Menu {
                    Button(action: onToggleDisabled) {
                        Label(
                            account.isDisabled ? "Enable in Proxy & Rotation" : "Disable in Proxy & Rotation",
                            systemImage: account.isDisabled ? "play.circle" : "pause.circle"
                        )
                    }
                    if showExclusiveActions {
                        Button(action: onUseOnlyThis) {
                            Label("Use Only This Account", systemImage: "scope")
                        }
                    }
                    if showEnableAllAction {
                        Button(action: onEnableAll) {
                            Label("Enable All Accounts", systemImage: "checkmark.circle")
                        }
                    }
                    Divider()
                    if account.quota?.needsVerification == true {
                        Button("Verify Account (Fresh Link)", action: onOpenVerification)
                            .disabled(verificationBusy)
                        Button("Copy Fresh Verification Link", action: onCopyVerification)
                            .disabled(verificationBusy)
                        Divider()
                    }
                    let warmUpDisabled = isWarmingUp || isRefreshing || account.quota?.needsVerification == true || account.quota?.isForbidden == true
                    Button("Warm Up All Windows") {
                        onWarmUp(.all)
                    }
                    .disabled(warmUpDisabled)
                    Button("Warm Up Gemini Only (cheapest Gemini)") {
                        onWarmUp(.geminiOnly)
                    }
                    .disabled(warmUpDisabled)
                    if GoogleAPIClient.accountSupportsClaude(account) {
                        Button("Warm Up Claude Only (claude-sonnet-5-5)") {
                            onWarmUp(.claudeOnly)
                        }
                        .disabled(warmUpDisabled)
                    }
                    Divider()
                    Button("Copy Refresh Token", action: onCopyRefreshToken)
                    Divider()
                    Button("Remove Account", role: .destructive, action: onDelete)
                } label: {
                    Image(systemName: "ellipsis")
                        .font(.system(size: 12, weight: .medium))
                        .foregroundStyle(.secondary)
                        .frame(width: 24, height: 20)
                        .contentShape(Rectangle())
                }
                .menuStyle(.borderlessButton)
                .menuIndicator(.hidden)
                .fixedSize()
                .help("More actions")
            }
        }
    }

    private var verificationBanner: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill")
                .foregroundStyle(.orange)
                .font(.system(size: 12))

            VStack(alignment: .leading, spacing: 1) {
                Text("Verification Required")
                    .font(.system(size: 11.5, weight: .semibold))
                    .foregroundStyle(.orange)
                Text("Fetches a fresh one-time link — open in a browser signed into \(account.email)")
                    .font(.system(size: 10.5))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }

            Spacer(minLength: 8)

            Button(action: onCopyVerification) {
                if isVerifying {
                    ProgressView().controlSize(.small).scaleEffect(0.65)
                } else {
                    Label("Copy Fresh Link", systemImage: "doc.on.doc")
                }
            }
            .buttonStyle(.bordered)
            .controlSize(.small)
            .disabled(verificationBusy)
            .help("Fetch a fresh one-time Google verification link and copy it to paste into the browser signed into \(account.email)")

            Button(action: onOpenVerification) {
                Label("Verify", systemImage: "arrow.up.right.square")
            }
            .buttonStyle(.borderedProminent)
            .tint(.orange)
            .controlSize(.small)
            .disabled(verificationBusy)
            .help("Fetch a fresh one-time Google verification link and open it in default browser")
        }
        .padding(.horizontal, 10)
        .padding(.vertical, 8)
        .background(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .fill(Color.orange.opacity(0.1))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 8, style: .continuous)
                .strokeBorder(Color.orange.opacity(0.28), lineWidth: 1)
        )
        .padding(.leading, 42)
    }

    @ViewBuilder
    private var quotaContent: some View {
        let warningMessage = (account.lastError?.isEmpty == false)
            ? account.lastError
            : ((transientRefreshError?.isEmpty == false) ? transientRefreshError : nil)

        VStack(alignment: .leading, spacing: 8) {
            if let err = warningMessage {
                HStack(spacing: 6) {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .foregroundStyle(.orange)
                        .font(.system(size: 11))
                    Text(err)
                        .font(.system(size: 11))
                        .foregroundStyle(.secondary)
                        .lineLimit(2)
                }
                .padding(.leading, 42)
            }

            if let quota = account.quota {
                let sortedModels = ModelQuota.sortedForDisplay(quota.models)
                if !quota.quotaGroups.isEmpty {
                    VStack(alignment: .leading, spacing: 8) {
                        LazyVGrid(columns: columns, spacing: 10) {
                            ForEach(quota.quotaGroups) { group in
                                DualQuotaGroupRow(group: group)
                            }
                        }
                        if !sortedModels.isEmpty {
                            modelDisclosure(models: sortedModels)
                        }
                    }
                    .padding(.leading, 42)
                } else if !sortedModels.isEmpty {
                    let visible = showAllModels ? sortedModels : Array(sortedModels.prefix(6))
                    VStack(alignment: .leading, spacing: 8) {
                        modelGrid(visible, spacing: 8)
                        if sortedModels.count > 6 {
                            Button(showAllModels ? "Show less" : "Show all \(sortedModels.count) models") {
                                withAnimation(.easeInOut(duration: 0.15)) { showAllModels.toggle() }
                            }
                            .buttonStyle(.plain)
                            .font(.system(size: 11))
                            .foregroundStyle(.secondary)
                        }
                    }
                    .padding(.leading, 42)
                } else if !quota.needsVerification && warningMessage == nil {
                    Text("No quota buckets returned — click refresh to probe.")
                        .font(.system(size: 11))
                        .foregroundStyle(.tertiary)
                        .padding(.leading, 42)
                }
            } else if warningMessage == nil {
                Text("Quota not loaded yet — click refresh.")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .padding(.leading, 42)
            }
        }
    }

    private func modelDisclosure(models: [ModelQuota]) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            Button {
                withAnimation(.easeInOut(duration: 0.15)) { showAllModels.toggle() }
            } label: {
                HStack(spacing: 4) {
                    Image(systemName: showAllModels ? "chevron.down" : "chevron.right")
                        .font(.system(size: 9, weight: .semibold))
                    Text(showAllModels ? "Hide per-model breakdown" : "Show \(models.count) models")
                        .font(.system(size: 10.5))
                }
                .foregroundStyle(.secondary)
            }
            .buttonStyle(.plain)

            if showAllModels {
                modelGrid(models, spacing: 6)
            }
        }
    }

    private func modelGrid(_ models: [ModelQuota], spacing: CGFloat) -> some View {
        TimelineView(.periodic(from: .now, by: 30)) { ctx in
            LazyVGrid(columns: columns, spacing: spacing) {
                ForEach(models) { model in
                    QuotaBarRow(
                        label: model.label,
                        percentage: model.effectivePercentage(now: ctx.date),
                        resetText: QuotaFormatting.formatResetCountdown(model.resetTime, now: ctx.date)
                    )
                }
            }
        }
    }

    private var avatarTint: Color {
        if account.lastError != nil || transientRefreshError != nil || account.quota?.isForbidden == true || account.quota?.needsVerification == true {
            return .orange
        }
        if isActiveCLI { return .green }
        return .accentColor
    }

    private var tierColor: Color {
        if account.isTrialSubscription {
            return .teal
        }
        switch account.normalizedTier {
        case "ULTRA": return .purple
        case "PRO": return .indigo
        default: return .secondary
        }
    }
}

struct DualQuotaGroupRow: View {
    let group: QuotaGroup

    var body: some View {
        TimelineView(.periodic(from: .now, by: 30)) { ctx in
            let ordered = group.orderedBuckets
            VStack(alignment: .leading, spacing: 5) {
                Text(group.displayName)
                    .font(.system(size: 11.5, weight: .semibold))
                    .lineLimit(1)
                    .truncationMode(.tail)

                ForEach(Array(ordered.enumerated()), id: \.element.id) { idx, bucket in
                    let pct = bucket.effectivePercentage(now: ctx.date)
                    let reset = QuotaFormatting.formatResetCountdown(bucket.resetTime, now: ctx.date)
                    let color = quotaBarColor(pct)
                    VStack(alignment: .leading, spacing: 2.5) {
                        HStack(spacing: 4) {
                            Text(bucket.shortWindowLabel)
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(.secondary)
                            Spacer(minLength: 4)
                            if !reset.isEmpty {
                                Text(reset)
                                    .font(.system(size: 9.5, design: .monospaced))
                                    .foregroundStyle(.tertiary)
                            }
                            Text("\(pct)%")
                                .font(.system(size: 10, weight: .semibold, design: .monospaced))
                                .foregroundStyle(color)
                        }
                        GeometryReader { geo in
                            ZStack(alignment: .leading) {
                                Capsule()
                                    .fill(Color.primary.opacity(0.08))
                                Capsule()
                                    .fill(color.opacity(idx == 0 ? 1.0 : 0.78))
                                    .frame(width: max(0, geo.size.width * CGFloat(pct) / 100.0))
                            }
                        }
                        .frame(height: idx == 0 ? 5 : 4)
                    }
                }
            }
        }
    }

    private func quotaBarColor(_ pct: Int) -> Color {
        if pct >= 50 { return .green }
        if pct >= 15 { return .orange }
        return .red
    }
}

struct QuotaBarRow: View {
    let label: String
    let percentage: Int
    let resetText: String

    var body: some View {
        VStack(alignment: .leading, spacing: 3) {
            HStack(spacing: 4) {
                Text(label)
                    .font(.system(size: 11, weight: .medium))
                    .lineLimit(1)
                    .truncationMode(.tail)
                Spacer(minLength: 4)
                if !resetText.isEmpty {
                    Text(resetText)
                        .font(.system(size: 10, design: .monospaced))
                        .foregroundStyle(.tertiary)
                }
                Text("\(percentage)%")
                    .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                    .foregroundStyle(barColor)
            }
            GeometryReader { geo in
                ZStack(alignment: .leading) {
                    Capsule()
                        .fill(Color.primary.opacity(0.08))
                    Capsule()
                        .fill(barColor)
                        .frame(width: max(0, geo.size.width * CGFloat(percentage) / 100.0))
                }
            }
            .frame(height: 5)
        }
    }

    private var barColor: Color {
        if percentage >= 50 { return .green }
        if percentage >= 15 { return .orange }
        return .red
    }
}
