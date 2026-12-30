import Foundation
import AppKit
import OpenAGCore

enum StatsExportFormat: Sendable { case csv, json }

/// The queue owns the generation. FIFO submission includes reads, clears and final flushes;
/// callbacks go to the main queue in the same order, even when an operation fails.
private final class StatsWriter: @unchecked Sendable {
    enum Operation: Sendable { case load, save([UsageEvent]), clear }
    enum Outcome: Sendable { case committed(UsageStatsDatabase), superseded(UsageStatsDatabase) }
    private let queue = DispatchQueue(label: "OpenAGManager.stats.writer", qos: .utility)
    private let store: UsageStatsStore
    private var generation: UInt64?

    init(_ store: UsageStatsStore) { self.store = store }

    func submit(_ operation: Operation, completion: @escaping @MainActor @Sendable (Result<Outcome, Error>) -> Void) {
        queue.async {
            let result = Result<Outcome, Error> {
                let db: UsageStatsDatabase
                switch operation {
                case .load:
                    db = try self.store.loadChecked()
                case .save(let events):
                    let expected = try self.generation ?? self.store.loadChecked().generation
                    do {
                        db = try self.store.saveDelta(events, expectedGeneration: expected)
                    } catch UsageStatsStore.StoreError.generationChanged {
                        // Another writer cleared this generation. Never retry its delta against
                        // the new generation, including on Quit. Ordinary I/O failures still retry.
                        let current = try self.store.loadChecked()
                        self.generation = current.generation
                        return .superseded(current)
                    }
                case .clear:
                    let expected = try self.generation ?? self.store.loadChecked().generation
                    db = try self.store.clearAll(expectedGeneration: expected)
                }
                self.generation = db.generation
                return .committed(db)
            }
            DispatchQueue.main.async { completion(result) }
        }
    }

    func drain() async {
        await withCheckedContinuation { reply in
            queue.async { DispatchQueue.main.async { reply.resume() } }
        }
    }

    // Bounded compatibility barrier for synchronous callers only. App shutdown awaits deliveries instead.
    func waitForImmediateWrite() {
        let done = DispatchSemaphore(value: 0)
        queue.async { done.signal() }
        _ = done.wait(timeout: .now() + .milliseconds(50))
    }
}

@MainActor
final class StatsEngine: ObservableObject {
    @Published var events: [UsageEvent] = []
    @Published var proxyEventsCount = 0
    @Published var nativeEventsCount = 0
    @Published var isRefreshingNative = false
    @Published var selectedRange: StatsTimeRange = .week7d {
        didSet { if oldValue != selectedRange { recomputeSnapshot() } }
    }
    @Published var selectedProvider: String? {
        didSet { if oldValue != selectedProvider { recomputeSnapshot() } }
    }
    @Published var snapshot: StatsSnapshot = .empty()
    @Published var banner: ProxyBanner?

    private let writer: StatsWriter
    private let cliReader: AntigravityCLIStatsReader
    private let autoLoadEnabled: Bool
    private let saveInterval: Duration
    private let logSink: (LogLevel, String) -> Void
    private var proxyEvents: [UsageEvent] = []
    private var nativeEvents: [UsageEvent] = []
    private var pending: [UsageEvent] = []
    private var saveTask: Task<Void, Never>?
    private var recomputeTask: Task<Void, Never>?
    private var computation: Task<Void, Never>?
    private var lastRecomputeAt: CFAbsoluteTime = 0
    private var nativeRefreshTask: Task<Void, Never>?
    private var lastNativeRefreshAt: Date?
    private var publishing = false
    private var clearing = false
    private var saving = false
    private var shuttingDown = false
    private var referenceDateOverride: Date?
    private nonisolated(unsafe) var activeObserver: NSObjectProtocol?

    init(store: UsageStatsStore = UsageStatsStore(), cliReader: AntigravityCLIStatsReader = AntigravityCLIStatsReader(),
         autoLoad: Bool = true, saveInterval: Duration = .seconds(5), logSink: @escaping (LogLevel, String) -> Void = { _, _ in }) {
        self.saveInterval = saveInterval
        writer = StatsWriter(store)
        self.cliReader = cliReader
        autoLoadEnabled = autoLoad
        self.logSink = logSink
        if autoLoad {
            submit(.load)
            activeObserver = NotificationCenter.default.addObserver(forName: NSApplication.didBecomeActiveNotification,
                object: nil, queue: .main) { [weak self] _ in
                Task { @MainActor in self?.refreshNativeStatsIfStale(minInterval: 8) }
            }
            refreshNativeStats(force: true)
        }
    }

    deinit {
        saveTask?.cancel()
        recomputeTask?.cancel()
        computation?.cancel()
        nativeRefreshTask?.cancel()
        if let activeObserver { NotificationCenter.default.removeObserver(activeObserver) }
    }

    func record(log: ProxyRequestLog) {
        let event = UsageEvent.from(log: log)
        proxyEvents.append(event)
        if proxyEvents.count > UsageStatsStore.maxRetainedEvents {
            proxyEvents.removeFirst(proxyEvents.count - UsageStatsStore.maxRetainedEvents)
        }
        proxyEventsCount = proxyEvents.count
        if autoLoadEnabled {
            pending.append(event)
            scheduleSave()
        }
        let elapsed = max(0, CFAbsoluteTimeGetCurrent() - lastRecomputeAt)
        if elapsed >= 0.5 { recomputeSnapshot(); return }
        guard recomputeTask == nil else { return }
        recomputeTask = Task { [weak self] in
            try? await Task.sleep(for: .seconds(0.5 - elapsed))
            guard !Task.isCancelled else { return }
            self?.recomputeSnapshot()
        }
    }

    func refreshNativeStatsIfStale(minInterval: TimeInterval = 5) {
        if let lastNativeRefreshAt, Date().timeIntervalSince(lastNativeRefreshAt) < minInterval { return }
        refreshNativeStats(force: false)
    }

    func refreshNativeStats(force: Bool = true) {
        guard autoLoadEnabled, !isRefreshingNative || force else { return }
        let previous = nativeRefreshTask
        previous?.cancel()
        isRefreshingNative = true
        nativeRefreshTask = Task { [weak self, cliReader] in
            await previous?.value
            guard !Task.isCancelled else { return }
            let loaded = await Task.detached(priority: .utility) { cliReader.loadEvents() }.value
            guard !Task.isCancelled, let self else { return }
            self.nativeEvents = loaded
            self.lastNativeRefreshAt = Date()
            self.isRefreshingNative = false
            self.recomputeSnapshot()
        }
    }

    func setDemoEvents(_ demoEvents: [UsageEvent], range: StatsTimeRange = .week7d, referenceDate: Date = Date()) {
        referenceDateOverride = referenceDate
        proxyEvents = demoEvents
        nativeEvents = []
        publishing = true
        selectedRange = range
        publishing = false
        recomputeSnapshot()
    }

    func reload() {
        guard autoLoadEnabled, !clearing, !shuttingDown else { return }
        recomputeSnapshot()
        // An in-flight save already reads the latest database and overlays pending events.
        if !saving { submit(pending.isEmpty ? .load : .save(pending)) }
        refreshNativeStats(force: true)
    }

    func toggleProviderFilter(_ provider: String) {
        selectedProvider = selectedProvider == provider ? nil : provider
    }

    func recomputeSnapshot() {
        guard !publishing else { return }
        recomputeTask?.cancel()
        recomputeTask = nil
        computation?.cancel()
        computation = nil
        lastRecomputeAt = CFAbsoluteTimeGetCurrent()
        proxyEventsCount = proxyEvents.count
        nativeEventsCount = nativeEvents.count
        let compute = snapshotWork()
        // Keep small interactive filter changes synchronous. Cancellation is the publication
        // generation: a superseded computation can never overwrite a newer filter or clear.
        if proxyEvents.count + nativeEvents.count <= 64 || !autoLoadEnabled {
            publish(compute())
        } else {
            computation = Task { [weak self] in
                let result = await Task.detached(priority: .userInitiated, operation: compute).value
                guard !Task.isCancelled else { return }
                self?.publish(result)
            }
        }
    }

    // Exports capture the user's selection at click time, independent of later UI recomputations.
    private func snapshotWork() -> @Sendable () -> ([UsageEvent], StatsSnapshot) {
        let now = referenceDateOverride ?? Date()
        return { [proxyEvents, nativeEvents, selectedRange, selectedProvider] in
            var merged = proxyEvents
            if !nativeEvents.isEmpty {
                var seen = Set<UUID>()
                merged.append(contentsOf: nativeEvents)
                merged.removeAll { !seen.insert($0.id).inserted }
                merged.sort { $0.timestamp < $1.timestamp }
            }
            return (merged, UsageAnalytics.compute(events: merged, range: selectedRange, providerFilter: selectedProvider, now: now))
        }
    }

    private func publish(_ result: ([UsageEvent], StatsSnapshot)) {
        publishing = true
        defer { publishing = false }
        events = result.0
        snapshot = result.1
        if selectedProvider != nil && snapshot.providerFilter == nil { selectedProvider = nil }
    }

    private func submit(_ operation: StatsWriter.Operation, completion: (@MainActor @Sendable () -> Void)? = nil) {
        // Acknowledge only the submitted prefix. Events arriving during a clear belong
        // to the next generation and must survive the old generation's removal.
        let acknowledged: Set<UUID>
        switch operation {
        case .load: acknowledged = []
        case .save(let delta):
            saving = true
            acknowledged = Set(delta.map(\.id))
        case .clear: acknowledged = Set(pending.map(\.id))
        }
        writer.submit(operation) { [weak self] result in
            defer { completion?() }
            guard let self else { return }
            if case .clear = operation { self.clearing = false }
            if case .save = operation { self.saving = false }
            switch result {
            case .success(.committed(let db)), .success(.superseded(let db)):
                if case .success(.superseded) = result {
                    let message = "Proxy statistics were cleared by another writer. Skipped the previous generation’s pending requests."
                    self.logSink(.warning, message)
                    self.flashBanner(message, isError: true)
                }
                self.pending.removeAll { acknowledged.contains($0.id) }
                self.proxyEvents = Array((db.events + self.pending).suffix(UsageStatsStore.maxRetainedEvents))
                self.recomputeSnapshot()
                if case .clear = operation { self.flashBanner("Cleared saved proxy statistics") }
            case .failure(let error):
                let message = "Statistics storage failed: \(error.localizedDescription)"
                self.logSink(.error, message)
                self.flashBanner(message, isError: true)
            }
            self.scheduleSave()
        }
    }

    func clearAll() {
        guard !clearing, !shuttingDown, autoLoadEnabled else { return }
        clearing = true
        submit(.clear)
    }

    private func scheduleSave() {
        // Fixed deadline, not trailing debounce: continuous traffic must reach disk too.
        guard !pending.isEmpty, saveTask == nil, !shuttingDown, !clearing, !saving else { return }
        saveTask = Task { [weak self, saveInterval] in
            try? await Task.sleep(for: saveInterval)
            guard !Task.isCancelled, let self else { return }
            self.saveTask = nil
            guard !self.clearing, !self.saving, !self.pending.isEmpty else { return }
            self.submit(.save(self.pending))
        }
    }

    func flushNow() {
        recomputeSnapshot()
        guard !clearing, !saving, !shuttingDown, !pending.isEmpty else { return }
        submit(.save(pending))
        writer.waitForImmediateWrite()
    }

    func flushForTermination() async {
        shuttingDown = true
        saveTask?.cancel()
        // A barrier, not a reload: reloading here could rebase an old delta onto an external clear.
        await writer.drain()
        guard !pending.isEmpty else { return }
        await withCheckedContinuation { reply in submit(.save(pending)) { reply.resume() } }
    }

    func export(to url: URL, format: StatsExportFormat, background: Bool = false) {
        let compute = snapshotWork()
        let write: @Sendable () -> Result<Int, Error> = {
            let (events, snapshot) = compute()
            return Self.writeExport(events, snapshot, url, format)
        }
        if background || proxyEvents.count + nativeEvents.count > 64 {
            Task { showExportResult(await Task.detached(priority: .utility, operation: write).value, url) }
        } else {
            showExportResult(write(), url)
        }
    }

    nonisolated private static func writeExport(_ events: [UsageEvent], _ snapshot: StatsSnapshot, _ url: URL,
                                                 _ format: StatsExportFormat) -> Result<Int, Error> {
        Result {
            var filtered = UsageAnalytics.filter(events: events, range: snapshot.range, now: snapshot.generatedAt)
            if let provider = snapshot.providerFilter { filtered.removeAll { $0.provider != provider } }
            guard !filtered.isEmpty else { return 0 }
            let data: Data
            switch format {
            case .csv: data = Data(UsageStatsStore.exportCSV(events: filtered).utf8)
            case .json: data = try UsageStatsStore.exportJSON(events: filtered)
            }
            try SystemOps.atomicReplace(path: url.path, data: data, mode: 0o600)
            return filtered.count
        }
    }

    private func showExportResult(_ result: Result<Int, Error>, _ url: URL) {
        switch result {
        case .success(0): flashBanner("No events in the selected range/filter to export", isError: true)
        case .success(let count): flashBanner("Exported \(count) event(s) to \(url.lastPathComponent)")
        case .failure(let error): flashBanner("Export failed: \(error.localizedDescription)", isError: true)
        }
    }

    func copySummaryToClipboard() {
        let compute = snapshotWork()
        Task {
            let (text, range) = await Task.detached {
                let snapshot = compute().1
                return (UsageAnalytics.markdownSummary(for: snapshot), snapshot.range)
            }.value
            NSPasteboard.general.clearContents()
            guard NSPasteboard.general.setString(text, forType: .string) else {
                flashBanner("Copy failed", isError: true); return
            }
            flashBanner("Copied \(range.displayTitle) summary to clipboard")
        }
    }

    private func flashBanner(_ text: String, isError: Bool = false) {
        let next = ProxyBanner(message: text, isError: isError)
        banner = next
        Task { [weak self] in
            try? await Task.sleep(nanoseconds: isError ? 5_000_000_000 : 3_500_000_000)
            if self?.banner?.id == next.id { self?.banner = nil }
        }
    }
}
