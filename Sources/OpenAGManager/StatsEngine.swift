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
    private let autoLoadEnabled: Bool
    private let logSink: (LogLevel, String) -> Void
    private var saveTask: Task<Void, Never>?
    private var hasPendingSave: Bool = false
    private var referenceDateOverride: Date? = nil
    private nonisolated(unsafe) var terminationObserver: NSObjectProtocol?

    init(
        store: UsageStatsStore = UsageStatsStore(),
        autoLoad: Bool = true,
        logSink: @escaping (LogLevel, String) -> Void = { _, _ in }
    ) {
        self.store = store
        self.autoLoadEnabled = autoLoad
        self.logSink = logSink
        let initialEvents = autoLoad ? store.load().events : []
        self.events = initialEvents
        self.snapshot = UsageAnalytics.compute(events: initialEvents, range: .week7d)

        if autoLoad {
            terminationObserver = NotificationCenter.default.addObserver(
                forName: NSApplication.willTerminateNotification,
                object: nil,
                queue: .main
            ) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.flushNow()
                }
            }
        }
    }

    deinit {
        if let observer = terminationObserver {
            NotificationCenter.default.removeObserver(observer)
        }
    }

    func record(log: ProxyRequestLog) {
        let ev = UsageEvent.from(log: log)
        events.append(ev)
        if events.count > UsageStatsStore.maxRetainedEvents {
            events.removeFirst(events.count - UsageStatsStore.maxRetainedEvents)
        }
        recomputeSnapshot()
        if autoLoadEnabled {
            scheduleSave()
        }
    }

    func setDemoEvents(_ demoEvents: [UsageEvent], range: StatsTimeRange = .week7d, referenceDate: Date = Date()) {
        referenceDateOverride = referenceDate
        events = demoEvents
        selectedRange = range
        recomputeSnapshot()
    }

    func reload() {
        guard autoLoadEnabled else { return }
        events = store.load().events
        recomputeSnapshot()
    }

    func toggleProviderFilter(_ provider: String) {
        if selectedProvider == provider {
            selectedProvider = nil
        } else {
            selectedProvider = provider
        }
    }

    func recomputeSnapshot() {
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

    func clearAll() {
        saveTask?.cancel()
        saveTask = nil
        hasPendingSave = false
        events.removeAll()
        recomputeSnapshot()
        if autoLoadEnabled {
            do {
                try store.clear()
                flashBanner("Cleared usage statistics")
                logSink(.info, "Cleared saved proxy usage statistics")
            } catch {
                flashBanner("Failed to clear stats: \(error.localizedDescription)", isError: true)
                logSink(.error, "Failed to clear usage_stats.json: \(error.localizedDescription)")
            }
        }
    }

    func export(to url: URL, format: StatsExportFormat) {
        var filtered = UsageAnalytics.filter(events: events, range: selectedRange, now: referenceDateOverride ?? Date())
        if let pf = selectedProvider, !pf.isEmpty {
            filtered = filtered.filter { $0.provider == pf }
        }
        let targetEvents = filtered.isEmpty ? events : filtered
        do {
            let data: Data
            switch format {
            case .csv:
                data = Data(UsageStatsStore.exportCSV(events: targetEvents).utf8)
            case .json:
                data = try UsageStatsStore.exportJSON(events: targetEvents)
            }
            try SystemOps.atomicReplace(path: url.path, data: data, mode: 0o600)
            flashBanner("Exported \(targetEvents.count) event(s) to \(url.lastPathComponent)")
            logSink(.success, "Exported \(targetEvents.count) usage event(s) to \(url.path)")
        } catch {
            flashBanner("Export failed: \(error.localizedDescription)", isError: true)
            logSink(.error, "Stats export failed: \(error.localizedDescription)")
        }
    }

    func copySummaryToClipboard() {
        let text = UsageAnalytics.markdownSummary(for: snapshot)
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(text, forType: .string)
        flashBanner("Copied \(selectedRange.displayTitle) summary to clipboard")
    }

    func flushNow() {
        guard autoLoadEnabled, hasPendingSave else { return }
        saveTask?.cancel()
        saveTask = nil
        hasPendingSave = false
        let db = UsageStatsDatabase(version: 1, events: events)
        _ = try? store.save(db)
    }

    private func scheduleSave() {
        hasPendingSave = true
        saveTask?.cancel()
        let snapshotEvents = events
        let storeRef = store
        saveTask = Task { [weak self] in
            try? await Task.sleep(nanoseconds: 1_000_000_000)
            guard !Task.isCancelled else { return }
            let result: Error? = await Task.detached(priority: .utility) {
                do {
                    _ = try storeRef.save(UsageStatsDatabase(version: 1, events: snapshotEvents))
                    return nil
                } catch {
                    return error
                }
            }.value
            await MainActor.run { [weak self] in
                guard let self else { return }
                self.hasPendingSave = false
                if let err = result {
                    self.logSink(.warning, "Failed to save usage_stats.json: \(err.localizedDescription)")
                }
            }
        }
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
