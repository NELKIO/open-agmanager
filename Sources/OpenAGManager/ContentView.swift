import SwiftUI
import AppKit
import OpenAGCore

enum AppTab: String, CaseIterable, Identifiable {
    case accounts = "Accounts"
    case proxy = "Proxy"
    case stats = "Stats"
    case patcher = "Patcher"

    var id: String { rawValue }

    var iconName: String {
        switch self {
        case .accounts: return "person.2.fill"
        case .proxy: return "network"
        case .stats: return "chart.bar.xaxis"
        case .patcher: return "bolt.shield.fill"
        }
    }
}

struct ContentView: View {
    @ObservedObject var patcher: PatcherEngine
    @ObservedObject var accounts: AccountsEngine
    @ObservedObject var proxy: ProxyEngine
    @ObservedObject var stats: StatsEngine
    @State private var selectedTab: AppTab
    @State private var showLog: Bool

    init(
        patcher: PatcherEngine,
        accounts: AccountsEngine,
        proxy: ProxyEngine,
        stats: StatsEngine,
        initialTab: AppTab = .accounts,
        showLog: Bool = false
    ) {
        self.patcher = patcher
        self.accounts = accounts
        self.proxy = proxy
        self.stats = stats
        _selectedTab = State(initialValue: initialTab)
        _showLog = State(initialValue: showLog)
    }

    var body: some View {
        VStack(spacing: 0) {
            headerBar
            Divider()

            Group {
                switch selectedTab {
                case .accounts:
                    AccountsTabView(engine: accounts)
                case .proxy:
                    ProxyTabView(engine: proxy, accounts: accounts)
                case .stats:
                    StatsTabView(
                        engine: stats,
                        managedAccounts: accounts.accounts,
                        isProxyRunning: proxy.isRunning,
                        onOpenProxy: { selectedTab = .proxy }
                    )
                case .patcher:
                    patcherTabBody
                }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)

            Divider()
            logSection
        }
        .frame(minWidth: 740, idealWidth: 800, minHeight: 580, idealHeight: 720)
        .background(Color(nsColor: .windowBackgroundColor))
    }

    // MARK: - Header

    private var headerBar: some View {
        HStack(spacing: 12) {
            ZStack {
                RoundedRectangle(cornerRadius: 10, style: .continuous)
                    .fill(
                        LinearGradient(
                            colors: [Color.accentColor.opacity(0.9), Color.indigo.opacity(0.85)],
                            startPoint: .topLeading,
                            endPoint: .bottomTrailing
                        )
                    )
                    .frame(width: 34, height: 34)
                Image(systemName: "bolt.shield.fill")
                    .font(.system(size: 16, weight: .semibold))
                    .foregroundStyle(.white)
            }

            VStack(alignment: .leading, spacing: 1) {
                HStack(spacing: 6) {
                    Text("Open AGManager")
                        .font(.system(size: 15, weight: .semibold))
                    Text("v2.2")
                        .font(.system(size: 10.5, weight: .medium, design: .monospaced))
                        .foregroundStyle(.secondary)
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1.5)
                        .background(Color.secondary.opacity(0.12), in: Capsule())
                }
                Text("Accounts · Proxy · Stats · Patcher")
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
            }

            Spacer()

            Picker("", selection: $selectedTab) {
                ForEach(AppTab.allCases) { tab in
                    Label(tab.rawValue, systemImage: tab.iconName)
                        .tag(tab)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .frame(width: 348)
        }
        .padding(.horizontal, 16)
        .padding(.vertical, 11)
        .background(.bar)
    }

    // MARK: - Patcher Tab

    private var patcherTabBody: some View {
        VStack(spacing: 0) {
            HStack {
                Text("Binary & IDE Patcher · Eligibility Bypass & Write Lock")
                    .font(.system(size: 11.5))
                    .foregroundStyle(.secondary)
                Spacer()
                Button {
                    Task { await patcher.rescanAll() }
                } label: {
                    HStack(spacing: 5) {
                        if patcher.isScanning {
                            ProgressView()
                                .controlSize(.small)
                                .scaleEffect(0.7)
                        } else {
                            Image(systemName: "arrow.clockwise")
                        }
                        Text("Rescan")
                    }
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(patcher.isBusy || patcher.isScanning)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 9)
            .background(Color(nsColor: .controlBackgroundColor).opacity(0.5))

            Divider()

            ScrollView {
                VStack(spacing: 12) {
                    ForEach(TargetKind.allCases) { kind in
                        if let state = patcher.states[kind] {
                            TargetCardView(
                                state: state,
                                isBusy: patcher.isBusy || patcher.isScanning,
                                hasCustomPath: patcher.customPath(for: kind) != nil,
                                onPatch: { Task { await patcher.patch(kind: kind) } },
                                onRestore: { Task { await patcher.restore(kind: kind) } },
                                onToggleLock: { Task { await patcher.toggleWriteLock(kind: kind) } },
                                onChoosePath: { choosePath(for: kind) },
                                onResetPath: { patcher.setCustomPath(nil, for: kind) }
                            )
                        }
                    }
                }
                .padding(16)
            }
        }
    }

    // MARK: - Log Section

    private var logSection: some View {
        VStack(spacing: 0) {
            HStack {
                Button {
                    withAnimation(.easeInOut(duration: 0.18)) {
                        showLog.toggle()
                    }
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: showLog ? "chevron.down" : "chevron.right")
                            .font(.system(size: 10, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text("Activity Log")
                            .font(.system(size: 11.5, weight: .semibold))
                            .foregroundStyle(.secondary)
                        Text("\(patcher.logs.count)")
                            .font(.system(size: 10, design: .monospaced))
                            .foregroundStyle(.tertiary)
                    }
                }
                .buttonStyle(.plain)

                Spacer()

                if showLog && !patcher.logs.isEmpty {
                    Button("Clear") {
                        patcher.clearLogs()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 14)
            .padding(.vertical, 8)
            .background(.bar)

            if showLog {
                ScrollViewReader { proxy in
                    ScrollView {
                        LazyVStack(alignment: .leading, spacing: 3) {
                            ForEach(patcher.logs) { entry in
                                LogRowView(entry: entry)
                                    .id(entry.id)
                            }
                        }
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .padding(.horizontal, 12)
                        .padding(.vertical, 8)
                    }
                    .frame(height: 120)
                    .background(Color(nsColor: .textBackgroundColor).opacity(0.65))
                    .onAppear {
                        if let lastId = patcher.logs.last?.id {
                            proxy.scrollTo(lastId, anchor: .bottom)
                        }
                    }
                    .onChange(of: patcher.logs.last?.id) { lastId in
                        if let lastId {
                            proxy.scrollTo(lastId, anchor: .bottom)
                        }
                    }
                }
            }
        }
    }

    // MARK: - File Picker

    private func choosePath(for kind: TargetKind) {
        let panel = NSOpenPanel()
        panel.title = "Select \(kind.title)"
        panel.canChooseFiles = true
        panel.canChooseDirectories = (kind != .agy)
        panel.allowsMultipleSelection = false
        panel.showsHiddenFiles = true
        panel.treatsFilePackagesAsDirectories = false

        if let current = patcher.states[kind]?.path {
            panel.directoryURL = URL(fileURLWithPath: current).deletingLastPathComponent()
        } else if kind == .agy {
            panel.directoryURL = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin")
        } else {
            panel.directoryURL = URL(fileURLWithPath: "/Applications")
        }

        if panel.runModal() == .OK, let url = panel.url {
            if kind == .agy, SystemOps.validatedBinaryPath(url.path) == nil {
                patcher.log(.error, "Select a supported Mach-O executable for the CLI.")
                return
            }
            patcher.setCustomPath(url.path, for: kind)
        }
    }
}

// MARK: - Target Card

struct TargetCardView: View {
    let state: TargetState
    let isBusy: Bool
    let hasCustomPath: Bool
    let onPatch: () -> Void
    let onRestore: () -> Void
    let onToggleLock: () -> Void
    let onChoosePath: () -> Void
    let onResetPath: () -> Void

    var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .top, spacing: 12) {
                ZStack {
                    RoundedRectangle(cornerRadius: 9, style: .continuous)
                        .fill(iconTint.opacity(0.14))
                        .frame(width: 36, height: 36)
                    Image(systemName: state.kind.iconName)
                        .font(.system(size: 16, weight: .medium))
                        .foregroundStyle(iconTint)
                }

                VStack(alignment: .leading, spacing: 2) {
                    Text(state.kind.title)
                        .font(.system(size: 13.5, weight: .semibold))
                    Text(state.kind.subtitle)
                        .font(.system(size: 11.5))
                        .foregroundStyle(.secondary)
                }

                Spacer()

                HStack(spacing: 6) {
                    if state.isWriteLocked {
                        Label("Locked", systemImage: "lock.fill")
                            .font(.system(size: 11, weight: .medium))
                            .foregroundStyle(.blue)
                            .padding(.horizontal, 8)
                            .padding(.vertical, 3)
                            .background(Color.blue.opacity(0.12), in: Capsule())
                    }
                    statusPill
                }
            }

            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    Text(state.path ?? "Not detected on this Mac")
                        .font(.system(size: 11.5, design: .monospaced))
                        .foregroundStyle(state.path != nil ? .primary : .tertiary)
                        .lineLimit(1)
                        .truncationMode(.middle)
                        .textSelection(.enabled)

                    if let path = state.path {
                        Button {
                            NSWorkspace.shared.activateFileViewerSelecting([URL(fileURLWithPath: path)])
                        } label: {
                            Image(systemName: "arrow.up.forward.square")
                                .font(.system(size: 11))
                                .foregroundStyle(.secondary)
                        }
                        .buttonStyle(.plain)
                        .help("Reveal in Finder")
                    }
                }

                Text(metaLine)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
            }
            .padding(.leading, 48)

            HStack(spacing: 8) {
                Button(action: onPatch) {
                    Label(isAlreadyPatched ? "Re-patch" : "Patch", systemImage: "wand.and.stars")
                }
                .buttonStyle(.borderedProminent)
                .tint(isAlreadyPatched ? .secondary : .accentColor)
                .controlSize(.small)
                .disabled(!isPatchable || isBusy)

                Button(action: onRestore) {
                    Label("Restore", systemImage: "arrow.uturn.backward")
                }
                .buttonStyle(.bordered)
                .controlSize(.small)
                .disabled(!state.isFound || !state.hasBackup || isScanningStatus || isBusy)

                Button(action: onToggleLock) {
                    Label(
                        state.isWriteLocked ? "Unlock write" : "Lock write",
                        systemImage: state.isWriteLocked ? "lock.open.fill" : "lock.fill"
                    )
                }
                .buttonStyle(.bordered)
                .tint(state.isWriteLocked ? .orange : nil)
                .controlSize(.small)
                .disabled(!state.isFound || isScanningStatus || isBusy)

                Spacer()

                if hasCustomPath {
                    Button("Auto") {
                        onResetPath()
                    }
                    .buttonStyle(.plain)
                    .font(.system(size: 11))
                    .foregroundStyle(.secondary)
                    .disabled(isBusy)
                }

                Button("Choose…", action: onChoosePath)
                    .buttonStyle(.bordered)
                    .controlSize(.small)
                    .disabled(isBusy)
            }
            .padding(.leading, 48)
        }
        .padding(14)
        .background(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .fill(Color(nsColor: .controlBackgroundColor))
        )
        .overlay(
            RoundedRectangle(cornerRadius: 12, style: .continuous)
                .strokeBorder(Color.primary.opacity(0.08), lineWidth: 1)
        )
    }

    private var isAlreadyPatched: Bool {
        if case .patched = state.status { return true }
        return false
    }

    private var isScanningStatus: Bool {
        if case .scanning = state.status { return true }
        return false
    }

    private var isPatchable: Bool {
        switch state.status {
        case .patched, .unpatched: return state.isFound
        case .scanning, .notFound, .error: return false
        }
    }

    private var iconTint: Color {
        switch state.status {
        case .patched: return .green
        case .unpatched: return .orange
        case .error: return .red
        case .scanning: return .accentColor
        case .notFound: return .secondary
        }
    }

    @ViewBuilder
    private var statusPill: some View {
        switch state.status {
        case .scanning:
            HStack(spacing: 4) {
                ProgressView()
                    .controlSize(.small)
                    .scaleEffect(0.65)
                Text("Scanning")
            }
            .font(.system(size: 11, weight: .medium))
            .foregroundStyle(.secondary)
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .background(Color.secondary.opacity(0.12), in: Capsule())

        case .patched:
            Label("Patched", systemImage: "checkmark.circle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.green)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.green.opacity(0.14), in: Capsule())

        case .unpatched:
            Label("Unpatched", systemImage: "exclamationmark.circle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.orange)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.orange.opacity(0.14), in: Capsule())

        case .notFound:
            Text("Not found")
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.secondary)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.secondary.opacity(0.12), in: Capsule())

        case .error:
            Label("Unsupported", systemImage: "xmark.circle.fill")
                .font(.system(size: 11, weight: .semibold))
                .foregroundStyle(.red)
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background(Color.red.opacity(0.14), in: Capsule())
        }
    }

    private var metaLine: String {
        guard state.isFound else {
            return "Not installed in default locations — click Choose… to select manually."
        }
        var parts: [String] = []
        if let v = state.version { parts.append("v\(v)") }
        if state.fileSize > 0 { parts.append(SystemOps.formatBytes(state.fileSize)) }
        parts.append(state.hasBackup ? "backup ready" : "no backup")
        if state.isWriteLocked { parts.append("uchg immutable") }
        switch state.status {
        case .patched(let d), .unpatched(let d):
            parts.append(d)
        case .error(let msg):
            parts.append(msg)
        default:
            break
        }
        if let ms = state.scanDurationMs {
            parts.append("\(ms) ms")
        }
        return parts.joined(separator: " · ")
    }
}

// MARK: - Log Row

struct LogRowView: View {
    let entry: LogEntry

    private static let timeFormatter: DateFormatter = {
        let f = DateFormatter()
        f.dateFormat = "HH:mm:ss"
        return f
    }()

    var body: some View {
        HStack(alignment: .top, spacing: 6) {
            Text(Self.timeFormatter.string(from: entry.timestamp))
                .foregroundStyle(.tertiary)
            Text(prefix)
                .foregroundStyle(color)
                .fontWeight(.semibold)
            Text(entry.message)
                .foregroundStyle(color == .secondary ? .primary : color)
                .textSelection(.enabled)
        }
        .font(.system(size: 11, design: .monospaced))
    }

    private var prefix: String {
        switch entry.level {
        case .info: return "[i]"
        case .step: return "[*]"
        case .success: return "[+]"
        case .warning: return "[!]"
        case .error: return "[x]"
        }
    }

    private var color: Color {
        switch entry.level {
        case .info: return .secondary
        case .step: return .cyan
        case .success: return .green
        case .warning: return .orange
        case .error: return .red
        }
    }
}
