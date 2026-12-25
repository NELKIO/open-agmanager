import SwiftUI
import AppKit
import OpenAGCore

private func trayError(_ error: String?) -> String? {
    guard let error, !error.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else { return nil }
    return error
}

struct MenuBarView: View {
    @ObservedObject var accounts: AccountsEngine
    @ObservedObject var proxy: ProxyEngine
    var launchAtLoginOverride: Bool? = nil
    @Environment(\.openWindow) private var openWindow
    @State private var launchAtLogin: Bool = SystemOps.isLaunchAtLoginEnabled()
    @AppStorage(TrayQuotaDisplayMode.storageKey) private var trayDisplayModeRaw: String = TrayQuotaDisplayMode.window5h.rawValue

    private var trayDisplayMode: TrayQuotaDisplayMode {
        TrayQuotaDisplayMode(rawValue: trayDisplayModeRaw) ?? .window5h
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            topHeader
            activeCLICard
            actionRow
            accountsListCard
            footerBar
        }
        .padding(12)
        .frame(width: 316)
        .onAppear {
            Task { await accounts.refreshAllQuotasIfStale(reason: "menu bar") }
        }
    }

    // MARK: - Top Header

    private var topHeader: some View {
        HStack(spacing: 8) {
            ZStack {
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color(red: 0.42, green: 0.45, blue: 1.0), Color(red: 0.56, green: 0.36, blue: 0.96)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 24, height: 24)
                Image(systemName: "bolt.shield.fill")
                    .font(.system(size: 12, weight: .semibold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 0) {
                Text("Open AGManager")
                    .font(.system(size: 12.5, weight: .semibold))
                Text(proxy.isRunning ? "Proxy active on :\(String(proxy.activePort))" : "Local proxy stopped")
                    .font(.system(size: 10))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            MenuGlassPill(
                isHighlighted: proxy.isRunning,
                highlightColor: .green,
                action: { proxy.toggleServer() }
            ) {
                HStack(spacing: 5) {
                    Circle()
                        .fill(proxy.isRunning ? Color.green : Color.secondary.opacity(0.6))
                        .frame(width: 6, height: 6)
                    Text(proxy.isRunning ? ":\(String(proxy.activePort))" : "Proxy Off")
                        .font(.system(size: 10.5, weight: .semibold, design: .monospaced))
                }
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
            }
            .help(proxy.isRunning ? "Stop local proxy" : "Start local proxy on port \(String(proxy.config.port))")
        }
    }

    // MARK: - Active CLI Card

    private var activeCLICard: some View {
        VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 6) {
                Text("ACTIVE CLI")
                    .font(.system(size: 9.5, weight: .bold))
                    .tracking(0.6)
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    trayDisplayModeRaw = trayDisplayMode.next.rawValue
                } label: {
                    HStack(spacing: 3) {
                        Image(systemName: "menubar.rectangle")
                            .font(.system(size: 8.5, weight: .semibold))
                        Text(trayDisplayMode.shortLabel)
                            .font(.system(size: 9, weight: .semibold, design: .monospaced))
                    }
                    .foregroundStyle(trayDisplayMode == .iconOnly ? .secondary : Color.accentColor)
                    .padding(.horizontal, 5.5)
                    .padding(.vertical, 2)
                    .background(
                        (trayDisplayMode == .iconOnly ? Color.primary.opacity(0.08) : Color.accentColor.opacity(0.14)),
                        in: Capsule()
                    )
                }
                .buttonStyle(.plain)
                .help(trayDisplayMode.helpDescription)

                if let active = accounts.activeCLIAccount, let badge = active.tierBadgeText {
                    TrayTierBadge(text: badge, isTrial: active.isTrialSubscription)
                }
            }

            if let active = accounts.activeCLIAccount {
                let needsVerif = active.quota?.needsVerification == true
                let isForbidden = active.quota?.isForbidden == true
                let isHardForbidden = isForbidden && !needsVerif
                let warningText = trayError(active.lastError) ?? trayError(accounts.transientRefreshErrors[active.id])
                let statusDotColor: Color = {
                    if isHardForbidden { return .red }
                    if needsVerif || warningText != nil || active.isDisabled { return .orange }
                    return .green
                }()

                HStack(spacing: 7) {
                    Circle()
                        .fill(statusDotColor)
                        .frame(width: 7, height: 7)
                        .shadow(color: statusDotColor.opacity(0.6), radius: 3)
                    Text(active.email)
                        .font(.system(size: 12.5, weight: .semibold))
                        .lineLimit(1)
                        .truncationMode(.middle)
                    Spacer()
                }

                if needsVerif {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 9.5))
                            .foregroundStyle(.orange)
                        Text("Verification required — open app")
                            .font(.system(size: 9.5, weight: .medium))
                            .foregroundStyle(.orange)
                            .lineLimit(1)
                    }
                } else if let err = warningText {
                    HStack(spacing: 4) {
                        Image(systemName: "exclamationmark.triangle.fill")
                            .font(.system(size: 9.5))
                            .foregroundStyle(isHardForbidden ? .red : .orange)
                        Text(err)
                            .font(.system(size: 9.5))
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                            .truncationMode(.tail)
                    }
                }

                if let groups = active.quota?.quotaGroups, !groups.isEmpty {
                    TimelineView(.periodic(from: .now, by: 30)) { ctx in
                        HStack(spacing: 10) {
                            ForEach(groups) { g in
                                let ordered = g.orderedBuckets
                                let primaryBucket = ordered.first(where: { $0.shortWindowLabel == "5h" }) ?? ordered.first
                                let weeklyBucket = ordered.first(where: { $0.shortWindowLabel == "7d" })
                                let mainPct = primaryBucket?.effectivePercentage(now: ctx.date)
                                    ?? (g.buckets.map { $0.effectivePercentage(now: ctx.date) }.min() ?? 0)
                                let resetText = primaryBucket.map { QuotaFormatting.formatResetCountdown($0.resetTime, now: ctx.date) } ?? ""
                                VStack(alignment: .leading, spacing: 3) {
                                    HStack(spacing: 4) {
                                        Text(shortGroupName(g.displayName))
                                            .font(.system(size: 10, weight: .medium))
                                            .foregroundStyle(.secondary)
                                        Spacer()
                                        Text("\(mainPct)%")
                                            .font(.system(size: 10, weight: .bold, design: .monospaced))
                                            .foregroundStyle(quotaColor(mainPct))
                                    }
                                    GeometryReader { geo in
                                        ZStack(alignment: .leading) {
                                            Capsule().fill(Color.primary.opacity(0.1))
                                            Capsule()
                                                .fill(quotaColor(mainPct))
                                                .frame(width: max(0, geo.size.width * CGFloat(mainPct) / 100.0))
                                        }
                                    }
                                    .frame(height: 4)

                                    if primaryBucket != nil || weeklyBucket != nil {
                                        HStack(spacing: 4) {
                                            let winLabel = primaryBucket?.shortWindowLabel ?? "5h"
                                            Text(resetText.isEmpty ? winLabel : "\(winLabel) · \(resetText)")
                                                .font(.system(size: 8.5, design: .monospaced))
                                                .foregroundStyle(.tertiary)
                                                .lineLimit(1)
                                                .truncationMode(.tail)
                                            Spacer(minLength: 2)
                                            if let w7 = weeklyBucket, w7.id != primaryBucket?.id {
                                                let w7Pct = w7.effectivePercentage(now: ctx.date)
                                                Text("7d \(w7Pct)%")
                                                    .font(.system(size: 8.5, weight: .medium, design: .monospaced))
                                                    .foregroundStyle(w7Pct < 20 ? quotaColor(w7Pct) : .secondary)
                                                    .lineLimit(1)
                                            }
                                        }
                                    }
                                }
                            }
                        }
                    }
                } else if let models = active.quota?.models, !models.isEmpty {
                    TimelineView(.periodic(from: .now, by: 30)) { ctx in
                        let pct = models.map { $0.effectivePercentage(now: ctx.date) }.max() ?? 0
                        VStack(alignment: .leading, spacing: 3) {
                            HStack(spacing: 4) {
                                Text("Available Models (\(models.count))")
                                    .font(.system(size: 10, weight: .medium))
                                    .foregroundStyle(.secondary)
                                Spacer()
                                Text("\(pct)%")
                                    .font(.system(size: 10, weight: .bold, design: .monospaced))
                                    .foregroundStyle(quotaColor(pct))
                            }
                            GeometryReader { geo in
                                ZStack(alignment: .leading) {
                                    Capsule().fill(Color.primary.opacity(0.1))
                                    Capsule()
                                        .fill(quotaColor(pct))
                                        .frame(width: max(0, geo.size.width * CGFloat(pct) / 100.0))
                                }
                            }
                            .frame(height: 4)
                        }
                    }
                }
            } else {
                Text("No linked CLI account")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
            }
        }
        .padding(10)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.06))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.09), lineWidth: 0.75)
        )
    }

    // MARK: - Quick Action Row

    private var actionRow: some View {
        HStack(spacing: 8) {
            Button {
                Task { await accounts.smartRotateCLI() }
            } label: {
                HStack(spacing: 5) {
                    if accounts.isSwitchingId != nil {
                        ProgressView().controlSize(.mini).scaleEffect(0.75)
                    } else {
                        Image(systemName: "sparkles")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    Text("Smart Rotate")
                        .font(.system(size: 11.5, weight: .semibold))
                }
                .foregroundStyle(.white)
                .frame(maxWidth: .infinity)
                .padding(.vertical, 6)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(
                            LinearGradient(
                                colors: [Color(red: 0.39, green: 0.41, blue: 0.96), Color(red: 0.56, green: 0.34, blue: 0.94)],
                                startPoint: .leading,
                                endPoint: .trailing
                            )
                        )
                )
            }
            .buttonStyle(.plain)
            .disabled(accounts.accounts.isEmpty || accounts.isSwitchingId != nil || accounts.isRefreshingAll || accounts.isWarmingUpAll)

            MenuGlassPill(action: { Task { await accounts.refreshAllQuotas() } }) {
                HStack(spacing: 4) {
                    if accounts.isRefreshingAll {
                        ProgressView().controlSize(.mini).scaleEffect(0.7)
                    } else {
                        Image(systemName: "arrow.clockwise")
                            .font(.system(size: 11, weight: .semibold))
                    }
                    Text("Refresh")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .padding(.horizontal, 11)
                .padding(.vertical, 6)
            }
            .disabled(accounts.accounts.isEmpty || accounts.isRefreshingAll || accounts.isWarmingUpAll)
        }
    }

    // MARK: - Accounts Switch List

    private var accountsListCard: some View {
        VStack(alignment: .leading, spacing: 4) {
            HStack {
                Text("ACCOUNTS")
                    .font(.system(size: 9.5, weight: .bold))
                    .tracking(0.6)
                    .foregroundStyle(.secondary)
                Spacer()
                Text(String(accounts.accounts.count))
                    .font(.system(size: 9.5, weight: .medium, design: .monospaced))
                    .foregroundStyle(.tertiary)
            }
            .padding(.horizontal, 4)
            .padding(.bottom, 2)

            if accounts.accounts.isEmpty {
                Text("No accounts configured")
                    .font(.system(size: 11))
                    .foregroundStyle(.tertiary)
                    .padding(8)
            } else if accounts.accounts.count > 6 {
                ScrollView {
                    accountsListRows
                }
                .frame(maxHeight: 210)
            } else {
                accountsListRows
            }
        }
        .padding(8)
        .background(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .fill(Color.primary.opacity(0.05))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 0.75)
        )
    }

    private var accountsListRows: some View {
        TimelineView(.periodic(from: .now, by: 30)) { ctx in
            accountRows(now: ctx.date)
        }
    }

    private func accountRows(now: Date) -> some View {
        VStack(spacing: 2) {
            ForEach(accounts.accounts) { acc in
                TrayAccountRow(
                    account: acc,
                    now: now,
                    transientError: accounts.transientRefreshErrors[acc.id],
                    isActive: accounts.isActiveInCLI(acc),
                    isSwitching: accounts.isSwitchingId == acc.id,
                    onSelect: {
                        guard !accounts.isActiveInCLI(acc),
                              accounts.isSwitchingId == nil,
                              !accounts.isRefreshingAll,
                              !accounts.isWarmingUpAll else { return }
                        Task { await accounts.switchToCLI(accountId: acc.id) }
                    }
                )
            }
        }
    }

    // MARK: - Footer

    private var footerBar: some View {
        HStack(spacing: 6) {
            MenuGlassPill(action: {
                openWindow(id: "main")
                NSApp.activate(ignoringOtherApps: true)
            }) {
                HStack(spacing: 5) {
                    Image(systemName: "macwindow")
                        .font(.system(size: 11))
                    Text("Open App")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .padding(.horizontal, 10)
                .padding(.vertical, 5)
            }

            MenuGlassPill(
                isHighlighted: launchAtLoginOverride ?? launchAtLogin,
                highlightColor: .cyan,
                action: {
                    let next = !launchAtLogin
                    let bundlePath = Bundle.main.bundlePath
                    let appPath = bundlePath.hasSuffix(".app") ? bundlePath : "/Applications/Open AGManager.app"
                    do {
                        try SystemOps.setLaunchAtLogin(next, appPath: appPath)
                        launchAtLogin = next
                    } catch {
                        accounts.logWarning("Failed to update Launch at Login: \(error.localizedDescription)")
                    }
                }
            ) {
                let isLoginOn = launchAtLoginOverride ?? launchAtLogin
                HStack(spacing: 4) {
                    Image(systemName: isLoginOn ? "checkmark.circle.fill" : "clock")
                        .font(.system(size: 10))
                    Text("Login")
                        .font(.system(size: 11, weight: .medium))
                }
                .padding(.horizontal, 8)
                .padding(.vertical, 5)
            }
            .help((launchAtLoginOverride ?? launchAtLogin) ? "Auto-start at login is enabled (click to disable)" : "Enable auto-start at login")

            Spacer()

            MenuGlassPill(action: {
                proxy.shutdownForAppTermination()
                NSApp.terminate(nil)
            }) {
                HStack(spacing: 4) {
                    Image(systemName: "power")
                        .font(.system(size: 10.5))
                    Text("Quit")
                        .font(.system(size: 11.5, weight: .medium))
                }
                .foregroundStyle(.secondary)
                .padding(.horizontal, 9)
                .padding(.vertical, 5)
            }
        }
        .onAppear {
            if let overrideVal = launchAtLoginOverride {
                launchAtLogin = overrideVal
            } else {
                launchAtLogin = SystemOps.isLaunchAtLoginEnabled()
            }
        }
    }

    private func shortGroupName(_ name: String) -> String {
        let lower = name.lowercased()
        if lower.contains("claude") { return "Claude" }
        if lower.contains("gemini") { return "Gemini" }
        return name
    }

    private func quotaColor(_ pct: Int) -> Color {
        if pct >= 50 { return Color(red: 0.28, green: 0.84, blue: 0.48) }
        if pct >= 15 { return Color(red: 0.98, green: 0.67, blue: 0.22) }
        return Color(red: 0.96, green: 0.36, blue: 0.36)
    }
}

// MARK: - Subcomponents

private struct TrayAccountRow: View {
    let account: ManagedAccount
    let now: Date
    var transientError: String? = nil
    let isActive: Bool
    let isSwitching: Bool
    let onSelect: () -> Void

    @State private var isHovered = false

    var body: some View {
        let pct = account.effectiveQuotaPercentage(now: now)
        let needsVerif = account.quota?.needsVerification == true
        let isHardForbidden = account.quota?.isForbidden == true && !needsVerif
        let hasPersistedError = isHardForbidden || (!needsVerif && trayError(account.lastError) != nil)
        let hasTransientError = trayError(transientError) != nil

        Button(action: onSelect) {
            HStack(spacing: 7) {
                if isSwitching {
                    ProgressView().controlSize(.mini).scaleEffect(0.7).frame(width: 13)
                } else if isActive {
                    Image(systemName: (needsVerif || hasPersistedError) ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                        .font(.system(size: 12))
                        .foregroundStyle(
                            hasPersistedError ? Color.red
                                : ((needsVerif || account.isDisabled || hasTransientError) ? Color.orange : Color(red: 0.28, green: 0.84, blue: 0.48))
                        )
                } else if account.isDisabled {
                    Image(systemName: "pause.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                } else if needsVerif {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                } else if hasPersistedError {
                    Image(systemName: "exclamationmark.circle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.red)
                } else if hasTransientError {
                    Image(systemName: "exclamationmark.triangle.fill")
                        .font(.system(size: 11))
                        .foregroundStyle(.orange)
                } else {
                    Circle()
                        .strokeBorder(Color.primary.opacity(0.28), lineWidth: 1.2)
                        .frame(width: 11, height: 11)
                        .padding(.horizontal, 0.5)
                }

                Text(account.email)
                    .font(.system(size: 11.5, weight: isActive ? .semibold : .regular))
                    .foregroundStyle(account.isDisabled ? .secondary : .primary)
                    .lineLimit(1)
                    .truncationMode(.middle)

                Spacer(minLength: 4)

                if let badge = account.tierBadgeText {
                    TrayTierBadge(
                        text: badge == "PRO · TRIAL" ? "TRIAL" : badge,
                        isTrial: account.isTrialSubscription
                    )
                }

                if account.quota != nil && !needsVerif && !hasPersistedError {
                    Text("\(pct)%")
                        .font(.system(size: 11, weight: .semibold, design: .monospaced))
                        .foregroundStyle(pctColor(pct))
                        .frame(width: 34, alignment: .trailing)
                } else {
                    Text("—")
                        .font(.system(size: 11, design: .monospaced))
                        .foregroundStyle(.tertiary)
                        .frame(width: 34, alignment: .trailing)
                }
            }
            .padding(.horizontal, 8)
            .padding(.vertical, 6)
            .background(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .fill(rowFill)
            )
            .overlay(
                RoundedRectangle(cornerRadius: 7, style: .continuous)
                    .strokeBorder(isActive ? Color.green.opacity(0.32) : Color.clear, lineWidth: 0.75)
            )
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }

    private var rowFill: Color {
        if isActive { return Color.green.opacity(0.14) }
        if isHovered { return Color.primary.opacity(0.09) }
        return Color.clear
    }

    private func pctColor(_ pct: Int) -> Color {
        if pct >= 50 { return Color(red: 0.28, green: 0.84, blue: 0.48) }
        if pct >= 15 { return Color(red: 0.98, green: 0.67, blue: 0.22) }
        return Color(red: 0.96, green: 0.36, blue: 0.36)
    }
}

private struct TrayTierBadge: View {
    let text: String
    let isTrial: Bool

    var body: some View {
        let fg: Color = isTrial
            ? Color(red: 0.36, green: 0.86, blue: 0.84)
            : Color(red: 0.66, green: 0.72, blue: 1.0)
        Text(text)
            .font(.system(size: 9, weight: .bold, design: .monospaced))
            .foregroundStyle(fg)
            .padding(.horizontal, 5)
            .padding(.vertical, 2)
            .background(fg.opacity(0.16), in: Capsule())
    }
}

private struct MenuGlassPill<Content: View>: View {
    var isHighlighted: Bool = false
    var highlightColor: Color = .accentColor
    let action: () -> Void
    @ViewBuilder let content: () -> Content

    @State private var isHovered = false

    var body: some View {
        Button(action: action) {
            content()
                .foregroundStyle(isHighlighted ? highlightColor : .primary)
                .background(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .fill(backgroundColor)
                )
                .overlay(
                    RoundedRectangle(cornerRadius: 8, style: .continuous)
                        .strokeBorder(borderColor, lineWidth: 0.75)
                )
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .onHover { isHovered = $0 }
    }

    private var backgroundColor: Color {
        if isHighlighted { return highlightColor.opacity(isHovered ? 0.24 : 0.16) }
        return Color.primary.opacity(isHovered ? 0.13 : 0.07)
    }

    private var borderColor: Color {
        if isHighlighted { return highlightColor.opacity(0.35) }
        return Color.primary.opacity(isHovered ? 0.16 : 0.09)
    }
}
