import Foundation
import AppKit
import OpenAGCore

enum StatsExportFormat {
    case csv
    case json
}

@MainActor
final class StatsEngine: ObservableObject {
    @Published var events: [UsageEvent] = []
    @Published var proxyEventsCount: Int = 0
    @Published var nativeEventsCount: Int = 0
    @Published var isRefreshingNative: Bool = false
    @Published var selectedRange: StatsTimeRange = .week7d {
        didSet {
            if oldValue != selectedRange {
                recomputeSnapshot()
            }
        }
    }
    @Published var selectedProvider: String? = nil {
        didSet {
            if oldValue != selectedProvider {
                recomputeSnapshot()
            }
        }
    }
    @Published var snapshot: StatsSnapshot
    @Published var banner: ProxyBanner? = nil

    private let store: UsageStatsStore
    private let cliReader: AntigravityCLIStatsReader
    private let autoLoadEnabled: Bool
    private let logSink: (LogLevel, String) -> Void
    private var proxyEvents: [UsageEvent] = []
    private var nativeEvents: [UsageEvent] = []
    private var saveTask: Task<Void, Never>?
    private var recomputeTask: Task<Void, Never>?
    private var lastRecomputeAt: CFAbsoluteTime = 0
    private var nativeRefreshTask: Task<Void, Never>?
    private var lastNativeRefreshAt: Date? = nil
    private var hasPendingSave: Bool = false
    private var isRecomputing: Bool = false
    private var referenceDateOverride: Date? = nil
    private nonisolated(unsafe) var terminationObserver: NSObjectProtocol?
    private nonisolated(unsafe) var activeObserver: NSObjectProtocol?

    init(
        store: UsageStatsStore = UsageStatsStore(),
        cliReader: AntigravityCLIStatsReader = AntigravityCLIStatsReader(),
        autoLoad: Bool = true,
        logSink: @escaping (LogLevel, String) -> Void = { _, _ in }
    ) {
        self.store = store
        self.cliReader = cliReader
        self.autoLoadEnabled = autoLoad
        self.logSink = logSink
        let initialProxy = autoLoad ? store.load().events : []
        self.proxyEvents = initialProxy
        self.proxyEventsCount = initialProxy.count
        self.events = initialProxy
        self.snapshot = UsageAnalytics.compute(events: initialProxy, range: .week7d)

        if autoLoad {
            terminationObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                MainActor.assumeIsolated { self?.flushNow() }
            }
            activeObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.didBecomeActiveNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.refreshNativeStatsIfStale(minInterval: 8)
                }
            }
            refreshNativeStats(force: true)
        }
    }

    deinit {
        saveTask?.cancel()
        recomputeTask?.cancel()
        nativeRefreshTask?.cancel()
        if let observer = terminationObserver {
            NotificationCenter.default.removeObserver(observer)
        }
        if let observer = activeObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func record(log: ProxyRequestLog) {
        let ev = UsageEvent.from(log: log)
        proxyEvents.append(ev)
        if proxyEvents.count > UsageStatsStore.maxRetainedEvents {
            proxyEvents.removeFirst(proxyEvents.count - UsageStatsStore.maxRetainedEvents)
        }
        proxyEventsCount = proxyEvents.count
        scheduleRecompute()
        if autoLoadEnabled {
            scheduleSave()
        }
    }

    private func scheduleRecompute() {
        let now = CFAbsoluteTimeGetCurrent()
        // Immediate UI update on quiet/single requests; coalesce rapid multi-agent bursts to ~2Hz.
        if now - lastRecomputeAt >= 0.5 {
            rebuildMergedAndCompute()
            return
        }
        guard recomputeTask == nil else { return }
        let delay = 0.5 - max(0, now - lastRecomputeAt)
        recomputeTask = Task { @MainActor [weak self] in
            try? await Task.sleep(for: .seconds(delay))
            guard !Task.isCancelled, let self else { return }
            self.rebuildMergedAndCompute()
        }
    }

    func refreshNativeStatsIfStale(minInterval: TimeInterval = 5) {
        guard autoLoadEnabled else { return }
        if let last = lastNativeRefreshAt, Date().timeIntervalSince(last) < minInterval {
            return
        }
        refreshNativeStats(force: false)
    }

    func refreshNativeStats(force: Bool = true) {
        guard autoLoadEnabled else { return }
        if isRefreshingNative && !force { return }
        let previous = nativeRefreshTask
        previous?.cancel()
        isRefreshingNative = true
        let reader = cliReader
        nativeRefreshTask = Task { [weak self] in
            // The detached SQLite read is synchronous; wait for it even after cancellation.
            await previous?.value
            guard !Task.isCancelled, self != nil else { return }
            let loaded = await Task.detached(priority: .utility) {
                reader.loadEvents()
            }.value
            guard !Task.isCancelled, let self else { return }
            self.nativeEvents = loaded
            self.lastNativeRefreshAt = Date()
            self.isRefreshingNative = false
            self.rebuildMergedAndCompute()
        }
    }

    func setDemoEvents(_ demoEvents: [UsageEvent], range: StatsTimeRange = .week7d, referenceDate: Date = Date()) {
        referenceDateOverride = referenceDate
        proxyEvents = demoEvents
        nativeEvents = []
        isRecomputing = true
        selectedRange = range
        isRecomputing = false
        rebuildMergedAndCompute()
    }

    func reload() {
        guard autoLoadEnabled else { return }
        flushStorage()
        if !hasPendingSave { proxyEvents = store.load().events }
        rebuildMergedAndCompute()
        refreshNativeStats(force: true)
    }

    func toggleProviderFilter(_ provider: String) {
        if selectedProvider == provider {
            selectedProvider = nil
        } else {
            selectedProvider = provider
        }
    }

    private func rebuildMergedAndCompute() {
        recomputeTask?.cancel()
        recomputeTask = nil
        lastRecomputeAt = CFAbsoluteTimeGetCurrent()
        if proxyEventsCount != proxyEvents.count { proxyEventsCount = proxyEvents.count }
        if nativeEventsCount != nativeEvents.count { nativeEventsCount = nativeEvents.count }

        if nativeEvents.isEmpty {
            events = proxyEvents
        } else if proxyEvents.isEmpty {
            events = nativeEvents
        } else {
            var seen = Set<UUID>()
            var combined: [UsageEvent] = []
            combined.reserveCapacity(proxyEvents.count + nativeEvents.count)
            for e in proxyEvents where seen.insert(e.id).inserted {
                combined.append(e)
            }
            for e in nativeEvents where seen.insert(e.id).inserted {
                combined.append(e)
            }
            combined.sort { $0.timestamp < $1.timestamp }
            events = combined
        }
        recomputeSnapshot()
    }

    func recomputeSnapshot() {
        guard !isRecomputing else { return }
        if recomputeTask != nil {
            rebuildMergedAndCompute()
            return
        }
        isRecomputing = true
        defer { isRecomputing = false }
        let now = referenceDateOverride ?? Date()
        let computed = UsageAnalytics.compute(
            events: events,
            range: selectedRange,
            providerFilter: selectedProvider,
            now: now
        )
        if selectedProvider != nil && computed.providerFilter == nil {
            selectedProvider = nil
        }
        snapshot = computed
    }

    /// Clears saved Local Proxy usage records (`usage_stats.json`). Never modifies `agy` CLI or IDE databases.
    func clearAll() {
        saveTask?.cancel()
        saveTask = nil
        hasPendingSave = false
        proxyEvents.removeAll()
        rebuildMergedAndCompute()
        if autoLoadEnabled {
            do {
                try store.clear()
                flashBanner("Cleared saved proxy statistics")
                logSink(.info, "Cleared saved proxy usage statistics (agy CLI / IDE history preserved)")
            } catch {
                flashBanner("Failed to clear stats: \(error.localizedDescription)", isError: true)
                logSink(.error, "Failed to clear usage_stats.json: \(error.localizedDescription)")
            }
        }
    }

    func export(to url: URL, format: StatsExportFormat) {
        if recomputeTask != nil { rebuildMergedAndCompute() }
        var filtered = UsageAnalytics.filter(events: events, range: snapshot.range, now: snapshot.generatedAt)
        if let pf = snapshot.providerFilter, !pf.isEmpty {
            filtered = filtered.filter { $0.provider == pf }
        }
        guard !filtered.isEmpty else {
            flashBanner("No events in the selected range/filter to export", isError: true)
            return
        }
        do {
            let data: Data
            switch format {
            case .csv:
                data = Data(UsageStatsStore.exportCSV(events: filtered).utf8)
            case .json:
                data = try UsageStatsStore.exportJSON(events: filtered)
            }
            try SystemOps.atomicReplace(path: url.path, data: data, mode: 0o600)
            flashBanner("Exported \(filtered.count) event(s) to \(url.lastPathComponent)")
            logSink(.success, "Exported \(filtered.count) usage event(s) to \(url.path)")
        } catch {
            flashBanner("Export failed: \(error.localizedDescription)", isError: true)
            logSink(.error, "Stats export failed: \(error.localizedDescription)")
        }
    }

    func copySummaryToClipboard() {
        if recomputeTask != nil { rebuildMergedAndCompute() }
        let text = UsageAnalytics.markdownSummary(for: snapshot)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        flashBanner("Copied \(selectedRange.displayTitle) summary to clipboard")
    }

    func flushNow() {
        if recomputeTask != nil { rebuildMergedAndCompute() }
        flushStorage()
    }

    private func flushStorage() {
        guard autoLoadEnabled, hasPendingSave || saveTask != nil else { return }
        hasPendingSave = true
        saveTask?.cancel()
        saveTask = nil
        do {
            try store.save(UsageStatsDatabase(version: 1, events: proxyEvents))
            hasPendingSave = false
        } catch {
            logSink(.error, "Failed to flush usage_stats.json: \(error.localizedDescription)")
        }
    }

    private func scheduleSave() {
        hasPendingSave = true
        // Fixed deadline, not trailing debounce: continuous traffic must reach disk too.
        guard saveTask == nil else { return }
        saveTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(5))
            guard !Task.isCancelled, let self else { return }
            let snapshotProxy = self.proxyEvents
            let storeRef = self.store
            self.hasPendingSave = false
            do {
                async let saved = Self.saveSnapshot(snapshotProxy, to: storeRef)
                _ = try await saved
            } catch {
                guard !Task.isCancelled else { return }
                self.hasPendingSave = true
                self.logSink(.warning, "Failed to save usage_stats.json: \(error.localizedDescription)")
            }
            guard !Task.isCancelled else { return }
            self.saveTask = nil
            if self.hasPendingSave { self.scheduleSave() }
        }
    }

    nonisolated private static func saveSnapshot(_ events: [UsageEvent], to store: UsageStatsStore) async throws -> UsageStatsDatabase {
        try store.save(UsageStatsDatabase(version: 1, events: events))
    }

    private func flashBanner(_ text: String, isError: Bool = false) {
        let next = ProxyBanner(message: text, isError: isError)
        banner = next
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: isError ? 5_000_000_000 : 3_500_000_000)
            await MainActor.run {
                if self?.banner?.id == next.id {
                    self?.banner = nil
                }
            }
        }
    }
}
