import Darwin
import Foundation
import os

/// Usage counts and durations are nonnegative, including when decoded from disk.
private func satAdd(_ a: Int, _ b: Int) -> Int {
    let (sum, overflow) = a.addingReportingOverflow(b)
    return overflow ? Int.max : sum
}

// MARK: - Usage Telemetry Event

public struct UsageEvent: Codable, Equatable, Identifiable, Sendable {
    public let id: UUID
    public let timestamp: Int64
    public let model: String
    public let baseModel: String
    public let effort: String?
    public let provider: String
    public let account: String?
    public let statusCode: Int
    public let durationMs: Int
    public let ttftMs: Int?
    public let inputTokens: Int
    public let outputTokens: Int
    public let cacheReadTokens: Int
    public let cacheWriteTokens: Int
    public let reasoningTokens: Int
    public let endpoint: String?
    public let isStream: Bool?
    public let error: String?

    public init(
        id: UUID = UUID(),
        timestamp: Int64 = Int64(Date().timeIntervalSince1970),
        model: String,
        baseModel: String? = nil,
        effort: String? = nil,
        provider: String,
        account: String? = nil,
        statusCode: Int,
        durationMs: Int,
        ttftMs: Int? = nil,
        inputTokens: Int = 0,
        outputTokens: Int = 0,
        cacheReadTokens: Int = 0,
        cacheWriteTokens: Int = 0,
        reasoningTokens: Int = 0,
        endpoint: String? = nil,
        isStream: Bool? = nil,
        error: String? = nil
    ) {
        self.id = id
        self.timestamp = timestamp
        self.model = model
        if let baseModel {
            self.baseModel = baseModel
            self.effort = effort
        } else {
            let parsed = Self.parseModelAndEffort(model)
            self.baseModel = parsed.baseModel
            self.effort = effort ?? parsed.effort
        }
        self.provider = provider
        self.account = account
        self.statusCode = statusCode
        self.durationMs = max(0, durationMs)
        self.ttftMs = ttftMs.map { max(0, $0) }
        self.inputTokens = max(0, inputTokens)
        self.outputTokens = max(0, outputTokens)
        self.cacheReadTokens = min(self.inputTokens, max(0, cacheReadTokens))
        self.cacheWriteTokens = min(self.inputTokens - self.cacheReadTokens, max(0, cacheWriteTokens))
        self.reasoningTokens = min(self.outputTokens, max(0, reasoningTokens))
        self.endpoint = endpoint
        self.isStream = isStream
        self.error = error
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try c.decodeIfPresent(UUID.self, forKey: .id) ?? UUID()
        self.timestamp = try c.decode(Int64.self, forKey: .timestamp)
        self.model = try c.decode(String.self, forKey: .model)
        self.baseModel = try c.decodeIfPresent(String.self, forKey: .baseModel) ?? Self.parseModelAndEffort(self.model).baseModel
        self.effort = try c.decodeIfPresent(String.self, forKey: .effort)
        self.provider = try c.decode(String.self, forKey: .provider)
        self.account = try c.decodeIfPresent(String.self, forKey: .account)
        self.statusCode = try c.decode(Int.self, forKey: .statusCode)
        self.durationMs = max(0, try c.decode(Int.self, forKey: .durationMs))
        self.ttftMs = try c.decodeIfPresent(Int.self, forKey: .ttftMs).map { max(0, $0) }
        self.inputTokens = max(0, try c.decodeIfPresent(Int.self, forKey: .inputTokens) ?? 0)
        self.outputTokens = max(0, try c.decodeIfPresent(Int.self, forKey: .outputTokens) ?? 0)
        self.cacheReadTokens = min(inputTokens, max(0, try c.decodeIfPresent(Int.self, forKey: .cacheReadTokens) ?? 0))
        self.cacheWriteTokens = min(inputTokens - cacheReadTokens, max(0, try c.decodeIfPresent(Int.self, forKey: .cacheWriteTokens) ?? 0))
        self.reasoningTokens = min(outputTokens, max(0, try c.decodeIfPresent(Int.self, forKey: .reasoningTokens) ?? 0))
        self.endpoint = try c.decodeIfPresent(String.self, forKey: .endpoint)
        self.isStream = try c.decodeIfPresent(Bool.self, forKey: .isStream)
        self.error = try c.decodeIfPresent(String.self, forKey: .error)
    }

    public var totalTokens: Int { satAdd(inputTokens, outputTokens) }
    public var uncachedInputTokens: Int { max(0, inputTokens - satAdd(cacheReadTokens, cacheWriteTokens)) }
    public var visibleOutputTokens: Int { max(0, outputTokens - reasoningTokens) }
    public var date: Date { Date(timeIntervalSince1970: TimeInterval(timestamp)) }
    public var isSuccess: Bool { (200..<300).contains(statusCode) }
    public var isCancelled: Bool { statusCode == 499 }
    public var isError: Bool { !isSuccess && !isCancelled }

    /// Effective generation window in milliseconds for output throughput (`tok/s`) calculation.
    /// Requires at least 20 output tokens and 150ms of active generation to avoid distorted spikes on tiny bursts.
    public var generationWindowMs: Int? {
        guard isSuccess, outputTokens >= 20, durationMs >= 150 else { return nil }
        if let ttft = ttftMs {
            let gen = durationMs - ttft
            return gen >= 150 ? gen : nil
        }
        return durationMs
    }

    public var tokensPerSecond: Double? {
        guard let genMs = generationWindowMs, genMs > 0 else { return nil }
        return Double(outputTokens) / (Double(genMs) / 1000.0)
    }

    public var displayModelName: String {
        UsageAnalytics.humanModelName(for: baseModel)
    }

    public static func from(log: ProxyRequestLog) -> UsageEvent {
        let modelSource = log.resolvedModel.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? log.requestedModel
            : log.resolvedModel
        let parsedModel = parseModelAndEffort(modelSource)
        let parsedRoute = parseRoute(log.routeLabel)
        let ep: String?
        let lowerPath = log.path.lowercased()
        if lowerPath.contains("messages") {
            ep = "anthropic"
        } else if lowerPath.contains("completions") {
            ep = "openai"
        } else {
            ep = nil
        }

        return UsageEvent(
            id: log.id,
            timestamp: Int64(log.timestamp.timeIntervalSince1970),
            model: modelSource,
            baseModel: parsedModel.baseModel,
            effort: parsedModel.effort,
            provider: parsedRoute.provider,
            account: parsedRoute.account,
            statusCode: log.statusCode,
            durationMs: log.durationMs,
            ttftMs: log.ttftMs,
            inputTokens: log.inputTokens ?? 0,
            outputTokens: log.outputTokens ?? 0,
            cacheReadTokens: log.cacheReadTokens ?? 0,
            cacheWriteTokens: log.cacheWriteTokens ?? 0,
            reasoningTokens: log.reasoningTokens ?? 0,
            endpoint: ep,
            isStream: log.isStream,
            error: log.error
        )
    }

    /// Splits `"gpt-6.2-sol (xhigh)"`, `"gemini-4-neon-high"`, or `"ag/claude-opus-5-5-medium"` into `(baseModel, effort)`.
    public static func parseModelAndEffort(_ raw: String) -> (baseModel: String, effort: String?) {
        var s = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !s.isEmpty else { return ("unknown", nil) }

        var detectedEffort: String? = nil
        let validEfforts = Set(["low", "medium", "high", "xhigh", "max", "ultra", "persistent"])

        if s.hasSuffix(")"), let openIdx = s.lastIndex(of: "(") {
            let inside = s[s.index(after: openIdx)..<s.index(before: s.endIndex)]
                .trimmingCharacters(in: .whitespacesAndNewlines)
                .lowercased()
            if validEfforts.contains(inside) {
                detectedEffort = inside
                s = String(s[..<openIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else if inside == "extra high" || inside == "extra-high" {
                detectedEffort = "xhigh"
                s = String(s[..<openIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            } else if inside == "none" {
                s = String(s[..<openIdx]).trimmingCharacters(in: .whitespacesAndNewlines)
            }
        }

        let lowerPrefix = s.lowercased()
        if lowerPrefix.hasPrefix("ag/") {
            s = String(s.dropFirst(3))
        } else if lowerPrefix.hasPrefix("antigravity/") {
            s = String(s.dropFirst("antigravity/".count))
        } else if lowerPrefix.hasPrefix("codex/") {
            s = String(s.dropFirst("codex/".count))
        }

        if s.lowercased().hasSuffix("[1m]") && s.count > 4 {
            s = String(s.dropLast(4)).trimmingCharacters(in: .whitespacesAndNewlines)
        }

        let lowerNow = s.lowercased()
        for (suffix, level) in [("-xhigh", "xhigh"), ("-high", "high"), ("-medium", "medium"), ("-low", "low")] {
            if lowerNow.hasSuffix(suffix) && s.count > suffix.count {
                if detectedEffort == nil {
                    detectedEffort = level
                }
                s = String(s.dropLast(suffix.count))
                break
            }
        }

        let cleaned = s.trimmingCharacters(in: .whitespacesAndNewlines)
        if cleaned.lowercased() == "gemini-4-helium" { return ("gemini-helium", detectedEffort) }
        return (cleaned.isEmpty ? raw : cleaned, detectedEffort)
    }

    /// Normalizes proxy `routeLabel` values into `(provider, account)`.
    public static func parseRoute(_ routeLabel: String) -> (provider: String, account: String?) {
        let trimmed = routeLabel.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return ("Unknown", nil) }

        let lower = trimmed.lowercased()
        if lower == "antigravity pool" || lower == "antigravity" {
            return ("Antigravity", nil)
        }
        if lower.hasPrefix("antigravity pool · ") {
            let acct = String(trimmed.dropFirst("Antigravity Pool · ".count)).trimmingCharacters(in: .whitespaces)
            return ("Antigravity", acct.isEmpty ? nil : acct)
        }
        if lower == "native codex" || lower == "codex" {
            return ("Codex", nil)
        }
        if (lower.hasPrefix("codex (") || lower.hasPrefix("native codex (")) && trimmed.hasSuffix(")"),
           let openIdx = trimmed.firstIndex(of: "(") {
            let inner = String(trimmed[trimmed.index(after: openIdx)..<trimmed.index(before: trimmed.endIndex)])
                .trimmingCharacters(in: .whitespacesAndNewlines)
            if inner.contains("@") {
                return ("Codex", inner)
            }
            return ("Codex", nil)
        }
        if trimmed.contains("@") && !trimmed.contains(" ") {
            return ("Antigravity", trimmed)
        }
        return (trimmed, nil)
    }
}

// MARK: - Persistent Store

public struct UsageStatsDatabase: Codable, Equatable, Sendable {
    public var version: Int
    public var events: [UsageEvent]

    /// Changes only on explicit reset. Legacy disk snapshots start at generation zero.
    public var generation: UInt64 { sourceGeneration ?? 0 }
    fileprivate var sourceGeneration: UInt64?
    private enum CodingKeys: String, CodingKey {
        case version, events
        case sourceGeneration = "generation"
    }

    public init(version: Int = 1, events: [UsageEvent] = [], generation: UInt64? = nil) {
        self.version = version
        self.events = events
        self.sourceGeneration = generation
    }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: CodingKeys.self)
        version = try c.decode(Int.self, forKey: .version)
        events = try c.decode([UsageEvent].self, forKey: .events)
        sourceGeneration = try c.decodeIfPresent(UInt64.self, forKey: .sourceGeneration) ?? 0
    }
}

public final class UsageStatsStore: Sendable {
    public enum StoreError: Error, Sendable { case generationChanged }
    // Compatibility for callers rebuilding a snapshot from only its events. New callers
    // should capture the generation with the delta, before scheduling asynchronous work.
    private let observedGeneration = OSAllocatedUnfairLock(initialState: UInt64(0))
    public static let maxRetainedEvents = 25_000
    public static let maxRetentionDays = 90

    public let fileURL: URL

    public static var defaultFileURL: URL {
        SystemOps.appSupportDirectory.appendingPathComponent("usage_stats.json")
    }

    public init(fileURL: URL = UsageStatsStore.defaultFileURL) {
        self.fileURL = fileURL
    }

    public func load() -> UsageStatsDatabase {
        (try? loadChecked()) ?? UsageStatsDatabase(generation: observedGeneration.withLock { $0 })
    }

    public func loadChecked() throws -> UsageStatsDatabase {
        let lock = try StoreLock(fileURL, timeout: nil)
        defer { withExtendedLifetime(lock) {} }
        let db = try readLocked()
        observedGeneration.withLock { $0 = db.generation }
        return db
    }

    private func readLocked() throws -> UsageStatsDatabase {
        var info = stat()
        guard lstat(fileURL.path, &info) == 0 else {
            if errno == ENOENT { return UsageStatsDatabase(generation: 0) }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw POSIXError(.EINVAL) }
        return try JSONDecoder().decode(UsageStatsDatabase.self, from: Data(contentsOf: fileURL))
    }

    @discardableResult
    public func save(_ db: UsageStatsDatabase, now: Date = Date()) throws -> UsageStatsDatabase {
        let expected = db.sourceGeneration ?? observedGeneration.withLock { $0 }
        return try saveDelta(db.events, expectedGeneration: expected, now: now)
    }

    @discardableResult
    public func saveDelta(_ events: [UsageEvent], expectedGeneration: UInt64, now: Date = Date()) throws -> UsageStatsDatabase {
        try merge(events, expectedGeneration: expectedGeneration, now: now)
    }

    private func merge(_ events: [UsageEvent], expectedGeneration: UInt64?, now: Date) throws -> UsageStatsDatabase {
        let lock = try StoreLock(fileURL, timeout: nil)
        defer { withExtendedLifetime(lock) {} }
        var db = try readLocked()
        guard expectedGeneration == nil || db.generation == expectedGeneration else { throw StoreError.generationChanged }
        var ids = Set<UUID>()
        db.events.append(contentsOf: events)
        db.events.removeAll { !ids.insert($0.id).inserted }
        let pruned = Self.prune(db, now: now)
        try Task.checkCancellation()
        try writeLocked(pruned)
        return pruned
    }

    /// Immediate append to the current generation. For queued writes use saveDelta instead.
    @discardableResult
    public func append(_ event: UsageEvent, now: Date = Date()) throws -> UsageStatsDatabase {
        try merge([event], expectedGeneration: nil, now: now)
    }

    public func clear() throws {
        try clearAll()
    }

    /// Commit this first; only discard in-memory events and pending writes after success.
    @discardableResult
    public func clearAll(expectedGeneration: UInt64? = nil) throws -> UsageStatsDatabase {
        let lock = try StoreLock(fileURL, timeout: nil)
        defer { withExtendedLifetime(lock) {} }
        var db = try readLocked()
        let generation = db.generation
        guard expectedGeneration == nil || expectedGeneration == generation else { throw StoreError.generationChanged }
        guard generation < UInt64.max else { throw POSIXError(.EOVERFLOW) }
        db.events = []
        db.sourceGeneration = generation + 1
        try Task.checkCancellation()
        try writeLocked(db)
        observedGeneration.withLock { $0 = generation + 1 }
        return db
    }

    public static func prune(_ db: UsageStatsDatabase, now: Date = Date()) -> UsageStatsDatabase {
        let cutoff = Int64(now.timeIntervalSince1970) - Int64(maxRetentionDays * 86_400)
        var filtered = db.events.filter { $0.timestamp >= cutoff }
        filtered.sort { $0.timestamp < $1.timestamp }
        if filtered.count > maxRetainedEvents {
            filtered.removeFirst(filtered.count - maxRetainedEvents)
        }
        return UsageStatsDatabase(version: db.version, events: filtered, generation: db.sourceGeneration)
    }

    private func writeLocked(_ db: UsageStatsDatabase) throws {
        let enc = JSONEncoder()
        enc.outputFormatting = [.sortedKeys]
        let data = try enc.encode(db)
        try SystemOps.atomicReplace(path: fileURL.path, data: data, mode: 0o600)
    }

    // MARK: - Export Helpers

    public static func exportCSV(events: [UsageEvent]) -> String {
        let iso = ISO8601DateFormatter()
        iso.formatOptions = [.withInternetDateTime]

        var lines: [String] = [
            "timestamp_iso,provider,account,model,base_model,effort,endpoint,is_stream,status_code,duration_ms,ttft_ms,tokens_per_sec,input_tokens,uncached_input_tokens,cache_read_tokens,cache_write_tokens,output_tokens,reasoning_tokens,total_tokens,error"
        ]
        lines.reserveCapacity(events.count + 1)

        for e in events.sorted(by: { $0.timestamp < $1.timestamp }) {
            let tpsStr = e.tokensPerSecond.map { String(format: "%.1f", $0) } ?? ""
            let streamStr = e.isStream.map { $0 ? "true" : "false" } ?? ""
            let cols: [String] = [
                iso.string(from: e.date),
                e.provider,
                e.account ?? "",
                e.model,
                e.baseModel,
                e.effort ?? "",
                e.endpoint ?? "",
                streamStr,
                String(e.statusCode),
                String(e.durationMs),
                e.ttftMs.map(String.init) ?? "",
                tpsStr,
                String(e.inputTokens),
                String(e.uncachedInputTokens),
                String(e.cacheReadTokens),
                String(e.cacheWriteTokens),
                String(e.outputTokens),
                String(e.reasoningTokens),
                String(e.totalTokens),
                e.error ?? ""
            ]
            lines.append(cols.map(csvEscape).joined(separator: ","))
        }
        return lines.joined(separator: "\n") + "\n"
    }

    public static func exportJSON(events: [UsageEvent]) throws -> Data {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        let db = UsageStatsDatabase(version: 1, events: events.sorted(by: { $0.timestamp < $1.timestamp }))
        return try enc.encode(db)
    }

    private static func csvEscape(_ field: String) -> String {
        if field.contains(",") || field.contains("\"") || field.contains("\n") || field.contains("\r") {
            return "\"" + field.replacingOccurrences(of: "\"", with: "\"\"") + "\""
        }
        return field
    }
}

// MARK: - Time Range & Analytics Models

public enum StatsTimeRange: String, CaseIterable, Identifiable, Sendable {
    case day24h = "24H"
    case week7d = "7D"
    case month30d = "30D"
    case all = "All"

    public var id: String { rawValue }

    public var displayTitle: String {
        switch self {
        case .day24h: return "Last 24 Hours"
        case .week7d: return "Last 7 Days"
        case .month30d: return "Last 30 Days"
        case .all: return "All Time"
        }
    }
}

public struct StatusCountStat: Identifiable, Equatable, Sendable {
    public let id: String
    public let label: String
    public let count: Int
    public let isError: Bool
}

public struct UsageSummary: Equatable, Sendable {
    public let totalRequests: Int
    public let successfulRequests: Int
    public let errorRequests: Int
    public let cancelledRequests: Int
    public let successRate: Double
    public let totalInputTokens: Int
    public let totalUncachedInputTokens: Int
    public let totalOutputTokens: Int
    public let totalVisibleOutputTokens: Int
    public let totalReasoningTokens: Int
    public let totalCacheReadTokens: Int
    public let totalCacheWriteTokens: Int
    public let totalTokens: Int
    public let cacheHitRate: Double
    public let avgTTFTMs: Int?
    public let p50TTFTMs: Int?
    public let p95TTFTMs: Int?
    public let p50DurationMs: Int?
    public let p95DurationMs: Int?
    public let avgTokensPerSec: Double?
    public let uniqueModels: Int
    public let uniqueProviders: Int
    public let topModelName: String?
    public let anthropicRequests: Int
    public let openAIRequests: Int
    public let agyCLIRequests: Int
    public let agyIDERequests: Int
    public let statusBreakdown: [StatusCountStat]

    public static let empty = UsageSummary(
        totalRequests: 0,
        successfulRequests: 0,
        errorRequests: 0,
        cancelledRequests: 0,
        successRate: 0,
        totalInputTokens: 0,
        totalUncachedInputTokens: 0,
        totalOutputTokens: 0,
        totalVisibleOutputTokens: 0,
        totalReasoningTokens: 0,
        totalCacheReadTokens: 0,
        totalCacheWriteTokens: 0,
        totalTokens: 0,
        cacheHitRate: 0,
        avgTTFTMs: nil,
        p50TTFTMs: nil,
        p95TTFTMs: nil,
        p50DurationMs: nil,
        p95DurationMs: nil,
        avgTokensPerSec: nil,
        uniqueModels: 0,
        uniqueProviders: 0,
        topModelName: nil,
        anthropicRequests: 0,
        openAIRequests: 0,
        agyCLIRequests: 0,
        agyIDERequests: 0,
        statusBreakdown: []
    )
}

public struct UsageTimeBucketModelSlice: Identifiable, Equatable, Sendable {
    public let id: String
    public let modelName: String
    public let tokens: Int
    public let requests: Int

    public init(id: String, modelName: String, tokens: Int, requests: Int) {
        self.id = id
        self.modelName = modelName
        self.tokens = tokens
        self.requests = requests
    }
}

public struct UsageTimeBucket: Identifiable, Equatable, Sendable {
    public let id: Int64
    public let bucketStart: Date
    public let bucketEnd: Date
    public let label: String
    public let requests: Int
    public let successCount: Int
    public let errorCount: Int
    public let cancelledCount: Int
    public let inputTokens: Int
    public let outputTokens: Int
    public let cacheReadTokens: Int
    public let cacheWriteTokens: Int
    public let reasoningTokens: Int
    public let avgTTFTMs: Int?
    public let avgDurationMs: Int?
    public let avgTokensPerSec: Double?
    public let modelSlices: [UsageTimeBucketModelSlice]
    public let isPartial: Bool

    public init(
        id: Int64,
        bucketStart: Date,
        bucketEnd: Date,
        label: String,
        requests: Int,
        successCount: Int,
        errorCount: Int,
        cancelledCount: Int = 0,
        inputTokens: Int,
        outputTokens: Int,
        cacheReadTokens: Int,
        cacheWriteTokens: Int,
        reasoningTokens: Int,
        avgTTFTMs: Int?,
        avgDurationMs: Int?,
        avgTokensPerSec: Double?,
        modelSlices: [UsageTimeBucketModelSlice],
        isPartial: Bool
    ) {
        self.id = id
        self.bucketStart = bucketStart
        self.bucketEnd = bucketEnd
        self.label = label
        self.requests = requests
        self.successCount = successCount
        self.errorCount = errorCount
        self.cancelledCount = cancelledCount
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.reasoningTokens = reasoningTokens
        self.avgTTFTMs = avgTTFTMs
        self.avgDurationMs = avgDurationMs
        self.avgTokensPerSec = avgTokensPerSec
        self.modelSlices = modelSlices
        self.isPartial = isPartial
    }

    public var totalTokens: Int { satAdd(inputTokens, outputTokens) }
}

public struct UsageCategoryStat: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let subtitle: String?
    public let requests: Int
    public let successCount: Int
    public let errorCount: Int
    public let cancelledCount: Int
    public let inputTokens: Int
    public let outputTokens: Int
    public let cacheReadTokens: Int
    public let cacheWriteTokens: Int
    public let reasoningTokens: Int
    public let avgTTFTMs: Int?
    public let avgDurationMs: Int?
    public let avgTokensPerSec: Double?
    public let tokenShare: Double
    public let requestShare: Double

    public init(
        id: String,
        name: String,
        subtitle: String?,
        requests: Int,
        successCount: Int,
        errorCount: Int,
        cancelledCount: Int = 0,
        inputTokens: Int,
        outputTokens: Int,
        cacheReadTokens: Int,
        cacheWriteTokens: Int,
        reasoningTokens: Int,
        avgTTFTMs: Int?,
        avgDurationMs: Int?,
        avgTokensPerSec: Double?,
        tokenShare: Double,
        requestShare: Double
    ) {
        self.id = id
        self.name = name
        self.subtitle = subtitle
        self.requests = requests
        self.successCount = successCount
        self.errorCount = errorCount
        self.cancelledCount = cancelledCount
        self.inputTokens = inputTokens
        self.outputTokens = outputTokens
        self.cacheReadTokens = cacheReadTokens
        self.cacheWriteTokens = cacheWriteTokens
        self.reasoningTokens = reasoningTokens
        self.avgTTFTMs = avgTTFTMs
        self.avgDurationMs = avgDurationMs
        self.avgTokensPerSec = avgTokensPerSec
        self.tokenShare = tokenShare
        self.requestShare = requestShare
    }

    public var totalTokens: Int { satAdd(inputTokens, outputTokens) }
    public var completedRequests: Int { max(0, requests - cancelledCount) }
    public var successRate: Double {
        completedRequests > 0
            ? min(1.0, max(0.0, Double(successCount) / Double(completedRequests)))
            : 0.0
    }
    public var cacheHitRate: Double {
        inputTokens > 0 ? min(1.0, max(0.0, Double(cacheReadTokens) / Double(inputTokens))) : 0
    }
    public var thinkingShare: Double {
        outputTokens > 0 ? min(1.0, max(0.0, Double(reasoningTokens) / Double(outputTokens))) : 0
    }
}

public struct UsageEffortStat: Identifiable, Equatable, Sendable {
    public let id: String
    public let level: String
    public let label: String
    public let requests: Int
    public let totalTokens: Int
    public let share: Double
}

public struct HourlyActivityPoint: Identifiable, Equatable, Sendable {
    public let id: Int
    public let hour: Int
    public let requests: Int
    public let totalTokens: Int
}

public struct StatsSnapshot: Equatable, Sendable {
    public let range: StatsTimeRange
    public let providerFilter: String?
    public let availableProviders: [String]
    public let generatedAt: Date
    public let filteredEventsCount: Int
    public let summary: UsageSummary
    public let timeBuckets: [UsageTimeBucket]
    public let topTimeSeriesModels: [String]
    public let providers: [UsageCategoryStat]
    public let models: [UsageCategoryStat]
    public let efforts: [UsageEffortStat]
    public let accounts: [UsageCategoryStat]
    public let hourlyProfile: [HourlyActivityPoint]
    public let recentEvents: [UsageEvent]
    public let recentErrors: [UsageEvent]

    public static func empty(range: StatsTimeRange = .week7d, providerFilter: String? = nil, now: Date = Date()) -> StatsSnapshot {
        StatsSnapshot(
            range: range,
            providerFilter: providerFilter,
            availableProviders: [],
            generatedAt: now,
            filteredEventsCount: 0,
            summary: .empty,
            timeBuckets: [],
            topTimeSeriesModels: [],
            providers: [],
            models: [],
            efforts: [],
            accounts: [],
            hourlyProfile: (0..<24).map { HourlyActivityPoint(id: $0, hour: $0, requests: 0, totalTokens: 0) },
            recentEvents: [],
            recentErrors: []
        )
    }
}

// MARK: - Analytics Engine (Pure & Deterministic)

public enum UsageAnalytics {

    public static func compute(
        events: [UsageEvent],
        range: StatsTimeRange,
        providerFilter: String? = nil,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> StatsSnapshot {
        let rangeEvents = filter(events: events, range: range, now: now, calendar: calendar)
        let availableProviders = Array(Set(rangeEvents.map(\.provider))).sorted()
        let activeFilter: String? = {
            guard let f = providerFilter, !f.isEmpty, availableProviders.contains(f) else { return nil }
            return f
        }()
        let filtered = activeFilter.map { pf in rangeEvents.filter { $0.provider == pf } } ?? rangeEvents

        guard !filtered.isEmpty else {
            let emptyBuckets = buildTimeBuckets(events: [], range: range, now: now, calendar: calendar)
            return StatsSnapshot(
                range: range,
                providerFilter: activeFilter,
                availableProviders: availableProviders,
                generatedAt: now,
                filteredEventsCount: 0,
                summary: .empty,
                timeBuckets: emptyBuckets.buckets,
                topTimeSeriesModels: emptyBuckets.topModels,
                providers: [],
                models: [],
                efforts: [],
                accounts: [],
                hourlyProfile: (0..<24).map { HourlyActivityPoint(id: $0, hour: $0, requests: 0, totalTokens: 0) },
                recentEvents: [],
                recentErrors: []
            )
        }

        var successCount = 0
        var errorCount = 0
        var cancelCount = 0
        var sumIn = 0
        var sumUncachedIn = 0
        var sumOut = 0
        var sumVisibleOut = 0
        var sumReasoning = 0
        var sumCacheRead = 0
        var sumCacheWrite = 0
        var tpsOutSum = 0
        var tpsGenMsSum = 0
        var ttfts: [Int] = []
        var durations: [Int] = []
        var modelKeys = Set<String>()
        var providerKeys = Set<String>()
        var anthReqs = 0
        var openaiReqs = 0
        var agyCLIReqs = 0
        var agyIDEReqs = 0
        var statusBuckets: [String: (label: String, count: Int, isError: Bool)] = [:]

        ttfts.reserveCapacity(filtered.count)
        durations.reserveCapacity(filtered.count)

        for e in filtered {
            if e.isSuccess {
                successCount += 1
                var cur = statusBuckets["2xx"] ?? ("2xx OK", 0, false)
                cur.count += 1
                statusBuckets["2xx"] = cur
            } else if e.isCancelled {
                cancelCount += 1
                var cur = statusBuckets["499"] ?? ("499 Stop", 0, false)
                cur.count += 1
                statusBuckets["499"] = cur
            } else {
                errorCount += 1
                let (key, label): (String, String)
                switch e.statusCode {
                case 429: (key, label) = ("429", "429 Limit")
                case 401, 403: (key, label) = ("401", "401/403 Auth")
                case 500..<600: (key, label) = ("5xx", "5xx Upstream")
                default: (key, label) = ("err-\(e.statusCode)", "\(e.statusCode) Err")
                }
                var cur = statusBuckets[key] ?? (label, 0, true)
                cur.count += 1
                statusBuckets[key] = cur
            }

            sumIn = satAdd(sumIn, e.inputTokens)
            sumUncachedIn = satAdd(sumUncachedIn, e.uncachedInputTokens)
            sumOut = satAdd(sumOut, e.outputTokens)
            sumVisibleOut = satAdd(sumVisibleOut, e.visibleOutputTokens)
            sumReasoning = satAdd(sumReasoning, e.reasoningTokens)
            sumCacheRead = satAdd(sumCacheRead, e.cacheReadTokens)
            sumCacheWrite = satAdd(sumCacheWrite, e.cacheWriteTokens)

            if let genMs = e.generationWindowMs {
                tpsOutSum = satAdd(tpsOutSum, e.outputTokens)
                tpsGenMsSum = satAdd(tpsGenMsSum, genMs)
            }
            if let t = e.ttftMs, t > 0 { ttfts.append(t) }
            if e.durationMs > 0 { durations.append(e.durationMs) }
            modelKeys.insert(e.baseModel.lowercased())
            providerKeys.insert(e.provider.lowercased())
            if e.endpoint == "anthropic" { anthReqs += 1 }
            else if e.endpoint == "openai" { openaiReqs += 1 }
            else if e.endpoint == "agy-cli" { agyCLIReqs += 1 }
            else if e.endpoint == "agy-ide" { agyIDEReqs += 1 }
        }

        let totalTokens = satAdd(sumIn, sumOut)
        let completedDenominator = max(1, filtered.count - cancelCount)
        let successRate = (filtered.count - cancelCount) > 0
            ? min(1.0, max(0.0, Double(successCount) / Double(completedDenominator)))
            : 0.0
        let cacheHitRate = sumIn > 0
            ? min(1.0, max(0.0, Double(sumCacheRead) / Double(sumIn)))
            : 0.0
        let sortedTTFTs = ttfts.sorted()
        let avgTTFT = ttfts.isEmpty ? nil : ttfts.reduce(0, satAdd) / ttfts.count
        let p50TTFT = percentile(sortedTTFTs, p: 0.50)
        let p95TTFT = percentile(sortedTTFTs, p: 0.95)
        let sortedDurations = durations.sorted()
        let p50 = percentile(sortedDurations, p: 0.50)
        let p95 = percentile(sortedDurations, p: 0.95)
        let avgTPS = tpsGenMsSum > 0 ? Double(tpsOutSum) / (Double(tpsGenMsSum) / 1000.0) : nil

        let otherErrKeys = statusBuckets.keys.filter { $0.hasPrefix("err-") }.sorted()
        let statusOrder = ["2xx", "429", "401", "5xx"] + otherErrKeys + ["499"]
        let statusList: [StatusCountStat] = statusOrder.compactMap { key in
            guard let item = statusBuckets[key], item.count > 0 else { return nil }
            return StatusCountStat(id: key, label: item.label, count: item.count, isError: item.isError)
        }

        // Provider breakdown shows all providers in range when unfiltered, or the selected provider when filtered
        let providers = buildCategoryBreakdown(
            events: rangeEvents,
            totalTokens: rangeEvents.reduce(0) { satAdd($0, $1.totalTokens) },
            totalRequests: rangeEvents.count,
            keyFn: { $0.provider },
            nameFn: { $0.provider },
            subtitleFn: { _ in nil }
        )

        let models = buildCategoryBreakdown(
            events: filtered,
            totalTokens: totalTokens,
            totalRequests: filtered.count,
            keyFn: { "\($0.baseModel.lowercased())|\($0.provider.lowercased())" },
            nameFn: { $0.displayModelName },
            subtitleFn: { $0.provider }
        )

        let accountEvents = filtered.filter { ($0.account ?? "").isEmpty == false }
        let accounts = buildCategoryBreakdown(
            events: accountEvents,
            totalTokens: accountEvents.reduce(0) { satAdd($0, $1.totalTokens) },
            totalRequests: accountEvents.count,
            keyFn: { "\($0.provider.lowercased())|\(($0.account ?? "").lowercased())" },
            nameFn: { $0.account ?? "" },
            subtitleFn: { $0.provider }
        )

        let efforts = buildEffortBreakdown(events: filtered)
        let timeSeries = buildTimeBuckets(events: filtered, range: range, now: now, calendar: calendar)
        let hourly = buildHourlyProfile(events: filtered, calendar: calendar)

        let summary = UsageSummary(
            totalRequests: filtered.count,
            successfulRequests: successCount,
            errorRequests: errorCount,
            cancelledRequests: cancelCount,
            successRate: successRate,
            totalInputTokens: sumIn,
            totalUncachedInputTokens: sumUncachedIn,
            totalOutputTokens: sumOut,
            totalVisibleOutputTokens: sumVisibleOut,
            totalReasoningTokens: sumReasoning,
            totalCacheReadTokens: sumCacheRead,
            totalCacheWriteTokens: sumCacheWrite,
            totalTokens: totalTokens,
            cacheHitRate: cacheHitRate,
            avgTTFTMs: avgTTFT,
            p50TTFTMs: p50TTFT,
            p95TTFTMs: p95TTFT,
            p50DurationMs: p50,
            p95DurationMs: p95,
            avgTokensPerSec: avgTPS,
            uniqueModels: modelKeys.count,
            uniqueProviders: providerKeys.count,
            topModelName: models.first?.name,
            anthropicRequests: anthReqs,
            openAIRequests: openaiReqs,
            agyCLIRequests: agyCLIReqs,
            agyIDERequests: agyIDEReqs,
            statusBreakdown: statusList
        )

        let newestFirst = filtered.sorted { a, b in
            if a.timestamp != b.timestamp { return a.timestamp > b.timestamp }
            return a.id.uuidString > b.id.uuidString
        }
        let recentEvents = Array(newestFirst.prefix(25))
        let recentErrors = Array(newestFirst.lazy.filter(\.isError).prefix(25))

        return StatsSnapshot(
            range: range,
            providerFilter: activeFilter,
            availableProviders: availableProviders,
            generatedAt: now,
            filteredEventsCount: filtered.count,
            summary: summary,
            timeBuckets: timeSeries.buckets,
            topTimeSeriesModels: timeSeries.topModels,
            providers: providers,
            models: models,
            efforts: efforts,
            accounts: accounts,
            hourlyProfile: hourly,
            recentEvents: recentEvents,
            recentErrors: recentErrors
        )
    }

    public static func filter(
        events: [UsageEvent],
        range: StatsTimeRange,
        now: Date = Date(),
        calendar: Calendar = .current
    ) -> [UsageEvent] {
        let nowSec = Int64(now.timeIntervalSince1970)
        let start: Date
        switch range {
        case .day24h:
            let currentHourStart = calendar.dateInterval(of: .hour, for: now)?.start ?? now
            start = calendar.date(byAdding: .hour, value: -23, to: currentHourStart) ?? currentHourStart.addingTimeInterval(-23 * 3600)
        case .week7d, .month30d, .all:
            let days = range == .all ? UsageStatsStore.maxRetentionDays : (range == .week7d ? 6 : 29)
            start = dayStart(offset: -days, from: calendar.startOfDay(for: now), calendar: calendar)
        }
        let cutoff = Int64(start.timeIntervalSince1970)
        return events.filter { $0.timestamp >= cutoff && $0.timestamp <= nowSec + 60 }
    }

    private static func dayStart(offset: Int, from date: Date, calendar: Calendar) -> Date {
        let shifted = calendar.date(byAdding: .day, value: offset, to: date)
            ?? date.addingTimeInterval(TimeInterval(offset * 86_400))
        return calendar.startOfDay(for: shifted)
    }

    // MARK: - Time Bucketing

    private struct BucketInterval {
        let start: Date
        let end: Date
        let startTs: Int64
        let endTs: Int64
    }

    private static func bucketIndex(for timestamp: Int64, in intervals: [BucketInterval]) -> Int? {
        // The filter allows up to 60s of clock skew, even across an hour or day boundary.
        if let last = intervals.last, timestamp >= last.endTs { return intervals.count - 1 }
        var lo = 0
        var hi = intervals.count - 1
        while lo <= hi {
            let mid = (lo + hi) >> 1
            let iv = intervals[mid]
            if timestamp < iv.startTs {
                hi = mid - 1
            } else if timestamp >= iv.endTs {
                lo = mid + 1
            } else {
                return mid
            }
        }
        return nil
    }

    private static func buildTimeBuckets(
        events: [UsageEvent],
        range: StatsTimeRange,
        now: Date,
        calendar: Calendar
    ) -> (buckets: [UsageTimeBucket], topModels: [String]) {
        var intervals: [BucketInterval] = []
        let isHourly: Bool
        let isDaily: Bool

        func appendDailyIntervals(count: Int, endingAt todayStart: Date) {
            intervals.reserveCapacity(count)
            for offset in (-(count - 1))...0 {
                let bStart = dayStart(offset: offset, from: todayStart, calendar: calendar)
                let bEnd = dayStart(offset: offset + 1, from: todayStart, calendar: calendar)
                intervals.append(BucketInterval(
                    start: bStart,
                    end: bEnd,
                    startTs: Int64(bStart.timeIntervalSince1970),
                    endTs: Int64(bEnd.timeIntervalSince1970)
                ))
            }
        }

        switch range {
        case .day24h:
            isHourly = true
            isDaily = false
            let currentHourStart = calendar.dateInterval(of: .hour, for: now)?.start ?? now
            intervals.reserveCapacity(24)
            for offset in -23...0 {
                let bStart = calendar.date(byAdding: .hour, value: offset, to: currentHourStart)
                    ?? currentHourStart.addingTimeInterval(TimeInterval(offset * 3600))
                let bEnd = calendar.date(byAdding: .hour, value: offset + 1, to: currentHourStart)
                    ?? bStart.addingTimeInterval(3600)
                intervals.append(BucketInterval(
                    start: bStart,
                    end: bEnd,
                    startTs: Int64(bStart.timeIntervalSince1970),
                    endTs: Int64(bEnd.timeIntervalSince1970)
                ))
            }
        case .week7d:
            isHourly = false
            isDaily = true
            appendDailyIntervals(count: 7, endingAt: calendar.startOfDay(for: now))
        case .month30d:
            isHourly = false
            isDaily = true
            appendDailyIntervals(count: 30, endingAt: calendar.startOfDay(for: now))
        case .all:
            let todayStart = calendar.startOfDay(for: now)
            if let earliestTs = events.map(\.timestamp).min() {
                let earliestDay = calendar.startOfDay(for: Date(timeIntervalSince1970: TimeInterval(earliestTs)))
                // Compare civil dates, not elapsed time from a possible 01:00 start of day.
                let components: Set<Calendar.Component> = [.era, .year, .month, .day]
                let first = calendar.dateComponents(components, from: earliestDay)
                let last = calendar.dateComponents(components, from: todayStart)
                var civil = calendar
                civil.timeZone = .gmt
                let spanDays = max(1, (civil.dateComponents([.day], from: first, to: last).day ?? 0) + 1)
                if spanDays <= 45 {
                    isHourly = false
                    isDaily = true
                    appendDailyIntervals(count: max(7, spanDays), endingAt: todayStart)
                } else {
                    isHourly = false
                    isDaily = false
                    let tomorrow = dayStart(offset: 1, from: todayStart, calendar: calendar)
                    var cursor = earliestDay
                    while cursor < tomorrow && intervals.count < 104 {
                        let next = min(tomorrow, dayStart(offset: 7, from: cursor, calendar: calendar))
                        guard next > cursor else { break }
                        intervals.append(BucketInterval(
                            start: cursor,
                            end: next,
                            startTs: Int64(cursor.timeIntervalSince1970),
                            endTs: Int64(next.timeIntervalSince1970)
                        ))
                        cursor = next
                    }
                }
            } else {
                isHourly = false
                isDaily = true
                appendDailyIntervals(count: 7, endingAt: todayStart)
            }
        }

        let bucketCount = intervals.count
        // Determine top models (up to 6 + optional "Other") over events landing in the time window
        var modelTotals: [String: (tokens: Int, requests: Int)] = [:]
        for e in events {
            guard bucketIndex(for: e.timestamp, in: intervals) != nil else { continue }
            let name = e.displayModelName
            var cur = modelTotals[name] ?? (0, 0)
            cur.tokens = satAdd(cur.tokens, e.totalTokens)
            cur.requests += 1
            modelTotals[name] = cur
        }
        let sortedModelNames = modelTotals.keys.sorted { a, b in
            let ta = modelTotals[a] ?? (0, 0)
            let tb = modelTotals[b] ?? (0, 0)
            if ta.tokens != tb.tokens { return ta.tokens > tb.tokens }
            if ta.requests != tb.requests { return ta.requests > tb.requests }
            return a.localizedCaseInsensitiveCompare(b) == .orderedAscending
        }
        let maxTrackedModels = 6
        let grandTotalBucketTokens = modelTotals.values.reduce(0) { satAdd($0, $1.tokens) }
        var topPrimaryNames: [String] = []
        for (rank, name) in sortedModelNames.enumerated() {
            guard topPrimaryNames.count < maxTrackedModels else { break }
            let tok = modelTotals[name]?.tokens ?? 0
            // Fold negligible (<0.5%) tail models beyond the top 2 into "Other" so high-volume charts
            // never get cluttered by invisible slivers or ghost outlines.
            if rank >= 2 && grandTotalBucketTokens > 0 && Double(tok) / Double(grandTotalBucketTokens) < 0.005 {
                continue
            }
            topPrimaryNames.append(name)
        }
        // The existing chart reserves the literal key "Other" for the tail. Give a real
        // model with that name its own unique, visible key even if it would otherwise be folded.
        var realOtherKey = "Other (model)"
        if modelTotals["Other"] != nil {
            while modelTotals[realOtherKey] != nil { realOtherKey += " ·" }
            if !topPrimaryNames.contains("Other") {
                if topPrimaryNames.count == maxTrackedModels { topPrimaryNames.removeLast() }
                topPrimaryNames.append("Other")
            }
        }
        let topPrimarySet = Set(topPrimaryNames)
        let hasOther = sortedModelNames.count > topPrimaryNames.count
        func seriesKey(_ name: String) -> String { name == "Other" ? realOtherKey : name }
        let seriesOrder = topPrimaryNames.map(seriesKey) + (hasOther ? ["Other"] : [])

        struct Acc {
            var requests = 0
            var successCount = 0
            var errorCount = 0
            var cancelledCount = 0
            var inputTokens = 0
            var outputTokens = 0
            var cacheReadTokens = 0
            var cacheWriteTokens = 0
            var reasoningTokens = 0
            var ttftSum = 0
            var ttftCount = 0
            var durSum = 0
            var durCount = 0
            var tpsOutSum = 0
            var tpsGenMsSum = 0
            var modelTokens: [String: Int] = [:]
            var modelRequests: [String: Int] = [:]
        }
        var accs = Array(repeating: Acc(), count: bucketCount)

        for e in events {
            guard let idx = bucketIndex(for: e.timestamp, in: intervals) else { continue }
            accs[idx].requests += 1
            if e.isSuccess {
                accs[idx].successCount += 1
            } else if e.isCancelled {
                accs[idx].cancelledCount += 1
            } else if e.isError {
                accs[idx].errorCount += 1
            }
            accs[idx].inputTokens = satAdd(accs[idx].inputTokens, e.inputTokens)
            accs[idx].outputTokens = satAdd(accs[idx].outputTokens, e.outputTokens)
            accs[idx].cacheReadTokens = satAdd(accs[idx].cacheReadTokens, e.cacheReadTokens)
            accs[idx].cacheWriteTokens = satAdd(accs[idx].cacheWriteTokens, e.cacheWriteTokens)
            accs[idx].reasoningTokens = satAdd(accs[idx].reasoningTokens, e.reasoningTokens)
            let mKey = topPrimarySet.contains(e.displayModelName) ? seriesKey(e.displayModelName) : "Other"
            accs[idx].modelTokens[mKey] = satAdd(accs[idx].modelTokens[mKey, default: 0], e.totalTokens)
            accs[idx].modelRequests[mKey, default: 0] += 1
            if let t = e.ttftMs, t > 0 {
                accs[idx].ttftSum = satAdd(accs[idx].ttftSum, t)
                accs[idx].ttftCount += 1
            }
            if e.durationMs > 0 {
                accs[idx].durSum = satAdd(accs[idx].durSum, e.durationMs)
                accs[idx].durCount += 1
            }
            if let genMs = e.generationWindowMs {
                accs[idx].tpsOutSum = satAdd(accs[idx].tpsOutSum, e.outputTokens)
                accs[idx].tpsGenMsSum = satAdd(accs[idx].tpsGenMsSum, genMs)
            }
        }

        let fmt = DateFormatter()
        fmt.calendar = calendar
        fmt.timeZone = calendar.timeZone
        fmt.locale = Locale(identifier: "en_US_POSIX")
        if isHourly {
            fmt.dateFormat = "HH:00"
        } else if isDaily && bucketCount <= 7 {
            fmt.dateFormat = "EEE"
        } else {
            fmt.dateFormat = "MMM d"
        }

        let nowTs = Int64(now.timeIntervalSince1970)
        let buckets: [UsageTimeBucket] = (0..<bucketCount).map { i in
            let iv = intervals[i]
            let a = accs[i]
            let tps = a.tpsGenMsSum > 0 ? Double(a.tpsOutSum) / (Double(a.tpsGenMsSum) / 1000.0) : nil
            let slices: [UsageTimeBucketModelSlice] = seriesOrder.compactMap { name in
                let tok = a.modelTokens[name] ?? 0
                let req = a.modelRequests[name] ?? 0
                guard tok > 0 || req > 0 else { return nil }
                return UsageTimeBucketModelSlice(id: name, modelName: name, tokens: tok, requests: req)
            }
            let isPartialBucket = (i == bucketCount - 1) && (nowTs >= iv.startTs) && (nowTs < iv.endTs)
            return UsageTimeBucket(
                id: iv.startTs,
                bucketStart: iv.start,
                bucketEnd: iv.end,
                label: fmt.string(from: iv.start),
                requests: a.requests,
                successCount: a.successCount,
                errorCount: a.errorCount,
                cancelledCount: a.cancelledCount,
                inputTokens: a.inputTokens,
                outputTokens: a.outputTokens,
                cacheReadTokens: a.cacheReadTokens,
                cacheWriteTokens: a.cacheWriteTokens,
                reasoningTokens: a.reasoningTokens,
                avgTTFTMs: a.ttftCount > 0 ? a.ttftSum / a.ttftCount : nil,
                avgDurationMs: a.durCount > 0 ? a.durSum / a.durCount : nil,
                avgTokensPerSec: tps,
                modelSlices: slices,
                isPartial: isPartialBucket
            )
        }
        return (buckets, seriesOrder)
    }

    // MARK: - Breakdowns

    private static func buildCategoryBreakdown(
        events: [UsageEvent],
        totalTokens: Int,
        totalRequests: Int,
        keyFn: (UsageEvent) -> String,
        nameFn: (UsageEvent) -> String,
        subtitleFn: (UsageEvent) -> String?
    ) -> [UsageCategoryStat] {
        struct Acc {
            let id: String
            let name: String
            let subtitle: String?
            var requests = 0
            var successCount = 0
            var errorCount = 0
            var cancelledCount = 0
            var inputTokens = 0
            var outputTokens = 0
            var cacheReadTokens = 0
            var cacheWriteTokens = 0
            var reasoningTokens = 0
            var ttftSum = 0
            var ttftCount = 0
            var durSum = 0
            var durCount = 0
            var tpsOutSum = 0
            var tpsGenMsSum = 0
        }

        var map: [String: Acc] = [:]
        for e in events {
            let key = keyFn(e)
            var a = map[key] ?? Acc(id: key, name: nameFn(e), subtitle: subtitleFn(e))
            a.requests += 1
            if e.isSuccess { a.successCount += 1 }
            else if e.isCancelled { a.cancelledCount += 1 }
            else if e.isError { a.errorCount += 1 }
            a.inputTokens = satAdd(a.inputTokens, e.inputTokens)
            a.outputTokens = satAdd(a.outputTokens, e.outputTokens)
            a.cacheReadTokens = satAdd(a.cacheReadTokens, e.cacheReadTokens)
            a.cacheWriteTokens = satAdd(a.cacheWriteTokens, e.cacheWriteTokens)
            a.reasoningTokens = satAdd(a.reasoningTokens, e.reasoningTokens)
            if let t = e.ttftMs, t > 0 {
                a.ttftSum = satAdd(a.ttftSum, t)
                a.ttftCount += 1
            }
            if e.durationMs > 0 {
                a.durSum = satAdd(a.durSum, e.durationMs)
                a.durCount += 1
            }
            if let genMs = e.generationWindowMs {
                a.tpsOutSum = satAdd(a.tpsOutSum, e.outputTokens)
                a.tpsGenMsSum = satAdd(a.tpsGenMsSum, genMs)
            }
            map[key] = a
        }

        return map.values
            .map { a in
                let tok = satAdd(a.inputTokens, a.outputTokens)
                let tokShare = totalTokens > 0
                    ? Double(tok) / Double(totalTokens)
                    : (totalRequests > 0 ? Double(a.requests) / Double(totalRequests) : 0)
                let reqShare = totalRequests > 0 ? Double(a.requests) / Double(totalRequests) : 0
                let tps = a.tpsGenMsSum > 0 ? Double(a.tpsOutSum) / (Double(a.tpsGenMsSum) / 1000.0) : nil
                return UsageCategoryStat(
                    id: a.id,
                    name: a.name,
                    subtitle: a.subtitle,
                    requests: a.requests,
                    successCount: a.successCount,
                    errorCount: a.errorCount,
                    cancelledCount: a.cancelledCount,
                    inputTokens: a.inputTokens,
                    outputTokens: a.outputTokens,
                    cacheReadTokens: a.cacheReadTokens,
                    cacheWriteTokens: a.cacheWriteTokens,
                    reasoningTokens: a.reasoningTokens,
                    avgTTFTMs: a.ttftCount > 0 ? a.ttftSum / a.ttftCount : nil,
                    avgDurationMs: a.durCount > 0 ? a.durSum / a.durCount : nil,
                    avgTokensPerSec: tps,
                    tokenShare: tokShare,
                    requestShare: reqShare
                )
            }
            .sorted {
                if $0.totalTokens != $1.totalTokens { return $0.totalTokens > $1.totalTokens }
                if $0.requests != $1.requests { return $0.requests > $1.requests }
                return $0.name < $1.name
            }
    }

    private static func buildEffortBreakdown(events: [UsageEvent]) -> [UsageEffortStat] {
        let orderedLevels: [(key: String, label: String)] = [
            ("low", "Low"),
            ("medium", "Medium"),
            ("high", "High"),
            ("xhigh", "XHigh"),
            ("max", "Max"),
            ("ultra", "Ultra"),
            ("persistent", "Persistent")
        ]
        var counts: [String: (req: Int, tok: Int)] = [:]
        var taggedTotal = 0

        for e in events {
            guard let eff = e.effort?.lowercased(), !eff.isEmpty else { continue }
            var cur = counts[eff] ?? (0, 0)
            cur.req += 1
            cur.tok = satAdd(cur.tok, e.totalTokens)
            counts[eff] = cur
            taggedTotal += 1
        }
        guard taggedTotal > 0 else { return [] }

        return orderedLevels.compactMap { item in
            guard let stat = counts[item.key], stat.req > 0 else { return nil }
            return UsageEffortStat(
                id: item.key,
                level: item.key,
                label: item.label,
                requests: stat.req,
                totalTokens: stat.tok,
                share: Double(stat.req) / Double(taggedTotal)
            )
        }
    }

    private static func buildHourlyProfile(events: [UsageEvent], calendar: Calendar) -> [HourlyActivityPoint] {
        var reqs = Array(repeating: 0, count: 24)
        var toks = Array(repeating: 0, count: 24)
        for e in events {
            let h = calendar.component(.hour, from: e.date)
            if (0..<24).contains(h) {
                reqs[h] += 1
                toks[h] = satAdd(toks[h], e.totalTokens)
            }
        }
        return (0..<24).map { h in
            HourlyActivityPoint(id: h, hour: h, requests: reqs[h], totalTokens: toks[h])
        }
    }

    private static func percentile(_ sorted: [Int], p: Double) -> Int? {
        guard !sorted.isEmpty else { return nil }
        let idx = min(sorted.count - 1, max(0, Int(ceil(Double(sorted.count) * p)) - 1))
        return sorted[idx]
    }

    // MARK: - Formatting & Display Helpers

    public static func humanModelName(for baseModel: String) -> String {
        switch baseModel.lowercased() {
        case "gemini-4-neon": return "Gemini 4 Neon"
        case "gemini-4-carbon": return "Gemini 4 Carbon"
        case "gemini-helium", "gemini-4-helium": return "Gemini Helium"
        case "gemini-4-hydrogen": return "Gemini 4 Hydrogen"
        case "gemini-3-flash": return "Gemini 3 Flash"
        case "gemini-3.8-flash": return "Gemini 3.8 Flash"
        case "gemini-3.7-flash": return "Gemini 3.7 Flash"
        case "gemini-3.6-flash": return "Gemini 3.6 Flash"
        case "gemini-pro-default": return "Gemini Pro"
        case "gemini-pro-orchestrator-neon": return "Orchestrator (Neon)"
        case "gemini-pro-orchestrator": return "Orchestrator (Carbon)"
        case "gemini-pro-orchestrator-argon": return "Orchestrator (Argon)"
        case "claude-opus-5-5": return "Claude Opus 5.5"
        case "claude-sonnet-5-5": return "Claude Sonnet 5.5"
        case "claude-haiku-5-5": return "Claude Haiku 5.5"
        case "claude-opus-5": return "Claude Opus 5"
        case "claude-sonnet-5": return "Claude Sonnet 5"
        case "claude-haiku-5": return "Claude Haiku 5"
        case "claude-opus-4-8": return "Claude Opus 4.8"
        case "claude-opus-4-7": return "Claude Opus 4.7"
        case "claude-opus-4-6": return "Claude Opus 4.6"
        case "claude-sonnet-4-6": return "Claude Sonnet 4.6"
        case "gpt-6.3-astra": return "GPT 6.3 Astra"
        case "gpt-6.2-sol": return "GPT 6.2 Sol"
        case "gpt-6.2-astra": return "GPT 6.2 Astra"
        case "gpt-6.1-terra": return "GPT 6.1 Terra"
        case "gpt-6.1-sol": return "GPT 6.1 Sol"
        case "gpt-6-astra": return "GPT 6 Astra"
        case "gpt-6-sol": return "GPT 6 Sol"
        case "gpt-6-luna": return "GPT 6 Luna"
        case "gpt-5.6-luna": return "GPT 5.6 Luna"
        case "gpt-5.4": return "GPT 5.4"
        case "gpt-5.3-codex": return "GPT 5.3 Codex"
        case "deepseek-v4-pro": return "DeepSeek V4 Pro"
        case "deepseek-flash": return "DeepSeek V4.1 Flash"
        default:
            if baseModel.lowercased().hasPrefix("gpt-") {
                let parts = baseModel.split(separator: "-")
                if parts.count >= 2 {
                    let formatted = parts.dropFirst().map { token in
                        let lower = String(token).lowercased()
                        if lower.first?.isNumber == true {
                            return String(token)
                        }
                        return lower.capitalized
                    }
                    return "GPT " + formatted.joined(separator: " ")
                }
            }
            return baseModel
        }
    }

    public static func formatCompactNumber(_ value: Int) -> String {
        let absVal = abs(value)
        let sign = value < 0 ? "-" : ""
        if absVal >= 1_000_000_000 {
            let v = Double(absVal) / 1_000_000_000.0
            return "\(sign)\(String(format: v >= 10 ? "%.1fB" : "%.2fB", v))"
        }
        if absVal >= 1_000_000 {
            let v = Double(absVal) / 1_000_000.0
            return "\(sign)\(String(format: v >= 10 ? "%.1fM" : "%.2fM", v))"
        }
        if absVal >= 1_000 {
            let v = Double(absVal) / 1_000.0
            return "\(sign)\(String(format: v >= 100 ? "%.0fK" : "%.1fK", v))"
        }
        return "\(value)"
    }

    public static func formatDurationMs(_ ms: Int) -> String {
        if ms < 1000 {
            return "\(ms)ms"
        }
        let sec = Double(ms) / 1000.0
        if sec < 60 {
            return String(format: "%.1fs", sec)
        }
        let mins = Int(sec) / 60
        let rem = Int(sec) % 60
        return "\(mins)m \(rem)s"
    }

    public static func formatPercent(_ fraction: Double) -> String {
        let pct = min(100.0, max(0.0, fraction * 100.0))
        if pct >= 99.95 || pct == 0 {
            return "\(Int(pct.rounded()))%"
        }
        return String(format: "%.1f%%", pct)
    }

    public static func formatTokensPerSec(_ tps: Double) -> String {
        guard tps.isFinite else { return "—" }
        let tps = min(1_000_000_000, max(0, tps))
        if tps >= 100 {
            return "\(Int(tps.rounded())) t/s"
        }
        return String(format: "%.1f t/s", tps)
    }

    public static func formatRelativeTime(timestamp: Int64, now: Date = Date()) -> String {
        let diff = Int64(now.timeIntervalSince1970) - timestamp
        if diff < 10 { return "just now" }
        if diff < 60 { return "\(diff)s ago" }
        if diff < 3600 { return "\(diff / 60)m ago" }
        if diff < 86_400 { return "\(diff / 3600)h ago" }
        if diff < 7 * 86_400 { return "\(diff / 86_400)d ago" }
        let fmt = DateFormatter()
        fmt.locale = Locale(identifier: "en_US_POSIX")
        fmt.dateFormat = "MMM d"
        return fmt.string(from: Date(timeIntervalSince1970: TimeInterval(timestamp)))
    }

    public static func markdownSummary(for snapshot: StatsSnapshot) -> String {
        let s = snapshot.summary
        let scope = snapshot.providerFilter.map { "\(snapshot.range.displayTitle) · \($0)" } ?? snapshot.range.displayTitle
        var lines: [String] = [
            "Open AGManager Usage Summary (\(scope))",
            "Requests: \(s.totalRequests) (\(formatPercent(s.successRate)) OK, \(s.errorRequests) err)",
            "Tokens: \(formatCompactNumber(s.totalTokens)) total (\(formatCompactNumber(s.totalInputTokens)) in · \(formatCompactNumber(s.totalOutputTokens)) out)"
        ]
        if s.totalCacheReadTokens > 0 || s.totalCacheWriteTokens > 0 {
            lines.append("Prompt Cache: \(formatCompactNumber(s.totalCacheReadTokens)) read (\(formatPercent(s.cacheHitRate)) hit) · \(formatCompactNumber(s.totalCacheWriteTokens)) write · \(formatCompactNumber(s.totalUncachedInputTokens)) fresh")
        }
        if s.totalReasoningTokens > 0 {
            lines.append("Reasoning Tokens: \(formatCompactNumber(s.totalReasoningTokens))")
        }
        var perfParts: [String] = []
        if let tps = s.avgTokensPerSec { perfParts.append("speed \(formatTokensPerSec(tps))") }
        if let ttft = s.avgTTFTMs { perfParts.append("avg TTFT \(formatDurationMs(ttft))") }
        if let p50 = s.p50DurationMs, let p95 = s.p95DurationMs {
            perfParts.append("p50 \(formatDurationMs(p50)) · p95 \(formatDurationMs(p95))")
        }
        if !perfParts.isEmpty {
            lines.append("Performance: \(perfParts.joined(separator: " · "))")
        }
        let providers = snapshot.providers.filter { snapshot.providerFilter == nil || $0.id == snapshot.providerFilter }
        if !providers.isEmpty {
            let provs = providers.prefix(5).map {
                "\($0.name): \(formatCompactNumber($0.totalTokens)) tok (\($0.requests) req)"
            }.joined(separator: " | ")
            lines.append("Providers: \(provs)")
        }
        if !snapshot.models.isEmpty {
            let mods = snapshot.models.prefix(5).map { m in
                let spd = m.avgTokensPerSec.map { " · \(formatTokensPerSec($0))" } ?? ""
                return "\(m.name): \(formatCompactNumber(m.totalTokens)) tok (\(m.requests) req\(spd))"
            }.joined(separator: " | ")
            lines.append("Top Models: \(mods)")
        }
        return lines.joined(separator: "\n")
    }
}
