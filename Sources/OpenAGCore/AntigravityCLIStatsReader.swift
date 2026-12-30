import Darwin
import Foundation
import SQLite3

/// Read-only, incremental telemetry reader for native Antigravity CLI (`~/.gemini/antigravity-cli/conversations/*.db`)
/// and Antigravity IDE (`~/.gemini/antigravity/conversations/*.db`) SQLite conversation databases.
///
/// Extracts exact per-generation usage from `gen_metadata` + timestamps from `steps.metadata` without
/// touching or locking active databases (uses read-only URI open with `immutable=1` fallback and per-file mtime/size caching).
public final class AntigravityCLIStatsReader: @unchecked Sendable {

    public struct SourceDirectory: Sendable, Equatable {
        public let url: URL
        public let providerLabel: String
        public let endpointTag: String

        public init(url: URL, providerLabel: String, endpointTag: String) {
            self.url = url
            self.providerLabel = providerLabel
            self.endpointTag = endpointTag
        }
    }

    public static func defaultSources(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [SourceDirectory] {
        [
            SourceDirectory(
                url: homeDirectory.appendingPathComponent(".gemini/antigravity-cli/conversations", isDirectory: true),
                providerLabel: "agy CLI",
                endpointTag: "agy-cli"
            ),
            SourceDirectory(
                url: homeDirectory.appendingPathComponent(".gemini/antigravity/conversations", isDirectory: true),
                providerLabel: "Antigravity IDE",
                endpointTag: "agy-ide"
            )
        ]
    }

    private struct FileStamp: Equatable {
        let seconds: Int
        let nanoseconds: Int
        let size: Int64
        let inode: UInt64

        init?(_ path: String) {
            var st = stat()
            guard stat(path, &st) == 0 else { return nil }
            seconds = st.st_mtimespec.tv_sec
            nanoseconds = st.st_mtimespec.tv_nsec
            size = st.st_size
            inode = st.st_ino
        }
    }

    private struct FileFingerprint: Equatable {
        let db: FileStamp?
        let wal: FileStamp?
        let journal: FileStamp?
        let changeCounter: Data?
        let walIndexHeader: Data?

        var canUseImmutable: Bool { (wal?.size ?? 0) == 0 && journal == nil }
    }

    private struct CachedFile {
        let fingerprint: FileFingerprint
        let events: [UsageEvent]
    }

    private let sources: [SourceDirectory]
    private let lock = NSLock()
    private var cache: [String: CachedFile] = [:]
    // Independent of the fingerprint cache: even a changing WAL can yield a valid but
    // uncacheable snapshot. A later authoritative step always takes precedence.
    private var firstSeen: [UUID: Int64] = [:]

    private func fallback(for id: UUID, proposed: Int64) -> Int64 {
        lock.withLock {
            if let timestamp = firstSeen[id] { return timestamp }
            firstSeen[id] = proposed
            return proposed
        }
    }

    public init(sources: [SourceDirectory] = AntigravityCLIStatsReader.defaultSources()) {
        self.sources = sources
    }

    /// Scans configured directories incrementally, re-parsing only `.db` files whose `.db` or `.db-wal` changed.
    public func loadEvents(now: Date = Date(), maxRetentionDays: Int = UsageStatsStore.maxRetentionDays) -> [UsageEvent] {
        let fm = FileManager.default
        let cutoffTs = Int64(now.timeIntervalSince1970) - Int64(maxRetentionDays * 86_400)
        var activePaths = Set<String>()
        var allEvents: [UsageEvent] = []

        for src in sources {
            guard let items = try? fm.contentsOfDirectory(
                at: src.url,
                includingPropertiesForKeys: nil,
                options: [.skipsHiddenFiles]
            ) else { continue }

            for fileURL in items where fileURL.pathExtension.lowercased() == "db" {
                let path = fileURL.path
                activePaths.insert(path)

                let fp = Self.fingerprint(for: fileURL)
                let latestMtime = Int64(max(fp.db?.seconds ?? 0, fp.wal?.seconds ?? 0, fp.journal?.seconds ?? 0))
                if latestMtime > 0 && latestMtime < (cutoffTs - 86_400) {
                    continue
                }

                let cached: [UsageEvent]? = lock.withLock {
                    if let entry = cache[path], entry.fingerprint == fp {
                        return entry.events
                    }
                    return nil
                }

                if let cached {
                    allEvents.append(contentsOf: cached)
                } else {
                    let result = Self.parseConversationDBWithCacheHint(
                        at: fileURL,
                        providerLabel: src.providerLabel,
                        endpointTag: src.endpointTag,
                        fallbackMtime: latestMtime > 0 ? latestMtime : Int64(now.timeIntervalSince1970),
                        allowImmutable: fp.canUseImmutable,
                        resolveFallback: fallback(for:proposed:)
                    )
                    if !result.cacheable && result.events.isEmpty {
                        allEvents.append(contentsOf: lock.withLock { cache[path]?.events ?? [] })
                        continue
                    }
                    let fpAfter = Self.fingerprint(for: fileURL)
                    if result.cacheable && fpAfter == fp {
                        lock.withLock {
                            cache[path] = CachedFile(fingerprint: fp, events: result.events)
                        }
                    }
                    allEvents.append(contentsOf: result.events)
                }
            }
        }

        // Retain firstSeen for this reader's lifetime: skipped, temporarily unreadable, or
        // aged-out databases may be edited again, and their old rows must not move forward.
        lock.withLock {
            for key in cache.keys where !activePaths.contains(key) {
                cache.removeValue(forKey: key)
            }
        }

        // Deduplicate by deterministic event ID in case the same conversation appears in both CLI and IDE dirs
        var dedupById: [UUID: UsageEvent] = [:]
        dedupById.reserveCapacity(allEvents.count)
        for ev in allEvents where ev.timestamp >= cutoffTs {
            if let existing = dedupById[ev.id] {
                if ev.totalTokens > existing.totalTokens
                    || (ev.totalTokens == existing.totalTokens && ev.endpoint == "agy-cli" && existing.endpoint != "agy-cli") {
                    dedupById[ev.id] = ev
                }
            } else {
                dedupById[ev.id] = ev
            }
        }

        return dedupById.values.sorted {
            if $0.timestamp != $1.timestamp { return $0.timestamp < $1.timestamp }
            return $0.id.uuidString < $1.id.uuidString
        }
    }

    private static func fingerprint(for dbURL: URL) -> FileFingerprint {
        func header(_ path: String, offset: off_t, count: Int) -> Data? {
            let fd = open(path, O_RDONLY | O_CLOEXEC)
            guard fd >= 0 else { return nil }
            defer { close(fd) }
            var bytes = [UInt8](repeating: 0, count: count)
            guard pread(fd, &bytes, count, offset) == count else { return nil }
            return Data(bytes)
        }
        let path = dbURL.path
        return FileFingerprint(db: FileStamp(path), wal: FileStamp(path + "-wal"), journal: FileStamp(path + "-journal"),
                               changeCounter: header(path, offset: 24, count: 4),
                               walIndexHeader: header(path + "-shm", offset: 0, count: 48))
    }

    // MARK: - SQLite Conversation DB Reader

    public static func parseConversationDB(
        at fileURL: URL,
        providerLabel: String,
        endpointTag: String,
        fallbackMtime: Int64
    ) -> [UsageEvent] {
        return parseConversationDBWithCacheHint(
            at: fileURL,
            providerLabel: providerLabel,
            endpointTag: endpointTag,
            fallbackMtime: fallbackMtime,
            allowImmutable: fingerprint(for: fileURL).canUseImmutable
        ).events
    }

    private static func parseConversationDBWithCacheHint(
        at fileURL: URL,
        providerLabel: String,
        endpointTag: String,
        fallbackMtime: Int64,
        allowImmutable: Bool,
        resolveFallback: ((UUID, Int64) -> Int64)? = nil
    ) -> (events: [UsageEvent], cacheable: Bool) {
        // Try normal read-only URI first (reads active -wal journal too); fall back to immutable=1 if locked/read-only dir
        if let events = queryDB(at: fileURL, immutable: false, providerLabel: providerLabel, endpointTag: endpointTag,
                                fallbackMtime: fallbackMtime, resolveFallback: resolveFallback) {
            return (events, true)
        }
        // A writer may have created a journal while the normal read was waiting.
        if allowImmutable, fingerprint(for: fileURL).canUseImmutable,
           let events = queryDB(at: fileURL, immutable: true, providerLabel: providerLabel, endpointTag: endpointTag,
                                fallbackMtime: fallbackMtime, resolveFallback: resolveFallback),
           fingerprint(for: fileURL).canUseImmutable {
            return (events, true)
        }
        return ([], false)
    }

    private static func queryDB(
        at fileURL: URL,
        immutable: Bool,
        providerLabel: String,
        endpointTag: String,
        fallbackMtime: Int64,
        resolveFallback: ((UUID, Int64) -> Int64)?
    ) -> [UsageEvent]? {
        var db: OpaquePointer?
        let escapedPath = fileURL.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? fileURL.path
        let uri = immutable ? "file:\(escapedPath)?mode=ro&immutable=1" : "file:\(escapedPath)?mode=ro"
        let flags = SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX

        guard sqlite3_open_v2(uri, &db, flags, nil) == SQLITE_OK, let handle = db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle, 150)
        guard sqlite3_exec(handle, "BEGIN DEFERRED", nil, nil, nil) == SQLITE_OK else { return nil }
        defer { _ = sqlite3_exec(handle, "ROLLBACK", nil, nil, nil) }

        // 1. Read step timestamps + responseId -> timestamp map from `steps`
        var stepTimestamps: [Int: Int64] = [:]
        var responseTimestamps: [String: Int64] = [:]

        var stepStmt: OpaquePointer?
        let stepPrepRC = sqlite3_prepare_v2(handle, "SELECT idx, metadata FROM steps", -1, &stepStmt, nil)
        if stepPrepRC == SQLITE_OK, let stmt = stepStmt {
            defer { sqlite3_finalize(stmt) }
            var stepRC: Int32 = SQLITE_OK
            while true {
                stepRC = sqlite3_step(stmt)
                if stepRC != SQLITE_ROW { break }
                let sidx = Int(sqlite3_column_int64(stmt, 0))
                guard let ptr = sqlite3_column_blob(stmt, 1) else { continue }
                let len = Int(sqlite3_column_bytes(stmt, 1))
                guard len > 0 else { continue }
                let data = Data(bytes: ptr, count: len)
                let parsed = parseStepMetadata(data)
                if let ts = parsed.timestamp {
                    stepTimestamps[sidx] = ts
                    if let rid = parsed.responseId, !rid.isEmpty {
                        responseTimestamps[rid] = ts
                    }
                }
            }
            guard stepRC == SQLITE_DONE else { return nil }
        } else {
            let errMsg = sqlite3_errmsg(handle).map { String(cString: $0).lowercased() } ?? ""
            guard errMsg.contains("no such table") else { return nil }
        }

        // 2. Read generation metadata rows from `gen_metadata`
        var genStmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT idx, data FROM gen_metadata ORDER BY idx", -1, &genStmt, nil) == SQLITE_OK,
              let stmt = genStmt else {
            let message = sqlite3_errmsg(handle).map { String(cString: $0).lowercased() } ?? ""
            return message.contains("no such table") ? [] : nil
        }
        defer { sqlite3_finalize(stmt) }

        let dbId = fileURL.deletingPathExtension().lastPathComponent
        var events: [UsageEvent] = []

        var genRC: Int32 = SQLITE_OK
        while true {
            genRC = sqlite3_step(stmt)
            if genRC != SQLITE_ROW { break }
            let gidx = Int(sqlite3_column_int64(stmt, 0))
            guard let ptr = sqlite3_column_blob(stmt, 1) else { continue }
            let len = Int(sqlite3_column_bytes(stmt, 1))
            guard len > 0 else { continue }
            let blob = Data(bytes: ptr, count: len)

            if let ev = parseGenMetadataBlob(
                blob,
                dbId: dbId,
                rowIdx: gidx,
                providerLabel: providerLabel,
                endpointTag: endpointTag,
                stepTimestamps: stepTimestamps,
                responseTimestamps: responseTimestamps,
                fallbackTimestamp: fallbackMtime,
                resolveFallback: resolveFallback
            ) {
                events.append(ev)
            }
        }
        guard genRC == SQLITE_DONE else { return nil }
        return events
    }

    // MARK: - Protobuf Decoding (Zero Dependencies, Exact Wire Format)

    struct ParsedStepMeta {
        let timestamp: Int64?
        let responseId: String?
    }

    static func parseStepMetadata(_ data: Data) -> ParsedStepMeta {
        var tsDone: Int64?
        var tsCreated: Int64?
        var responseId: String?

        for field in parseProtobufFields(data) {
            switch (field.number, field.wireType) {
            case (7, 2): // completedAt Timestamp
                if let ts = parseProtoTimestampSeconds(field.bytes) { tsDone = ts }
            case (8, 2): // fallback Timestamp
                if tsDone == nil, let ts = parseProtoTimestampSeconds(field.bytes) { tsDone = ts }
            case (1, 2): // createdAt Timestamp
                if let ts = parseProtoTimestampSeconds(field.bytes) { tsCreated = ts }
            case (35, 2): // responseId
                if let s = String(data: field.bytes, encoding: .utf8), !s.isEmpty {
                    responseId = s
                }
            default:
                break
            }
        }
        return ParsedStepMeta(timestamp: tsDone ?? tsCreated, responseId: responseId)
    }

    static func parseGenMetadataBlob(
        _ data: Data,
        dbId: String,
        rowIdx: Int,
        providerLabel: String,
        endpointTag: String,
        stepTimestamps: [Int: Int64],
        responseTimestamps: [String: Int64],
        fallbackTimestamp: Int64,
        resolveFallback: ((UUID, Int64) -> Int64)? = nil
    ) -> UsageEvent? {
        var f1Data: Data?
        var topError: String?
        var stepIndices: [Int] = []

        for field in parseProtobufFields(data) {
            switch (field.number, field.wireType) {
            case (1, 2):
                if f1Data == nil { f1Data = Data() }
                f1Data?.append(field.bytes)
            case (2, 2): // packed varint step indices
                stepIndices.append(contentsOf: decodePackedVarints(field.bytes))
            case (2, 0): // single varint step index
                stepIndices.append(Int(truncatingIfNeeded: field.varint))
            case (5, 2): // top-level error string (e.g. "context canceled", "PERMISSION_DENIED...")
                if let s = String(data: field.bytes, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                    topError = s
                }
            default:
                break
            }
        }

        guard f1Data != nil || topError != nil else { return nil }
        let f1 = f1Data ?? Data()

        var rawModel19: String?
        var displayLabel21: String?
        var trajectorySource: String?
        var nestedError: String?
        var ttftMs: Int?
        var streamMs: Int?

        var freshInput = 0
        var outputTokens = 0
        var cacheReadTokens = 0
        var reasoningTokens = 0
        var visibleOutputTokens = 0
        var responseId: String?

        for field in parseProtobufFields(f1) {
            switch (field.number, field.wireType) {
            case (4, 2): // usage / responseMetadata
                for uf in parseProtobufFields(field.bytes) {
                    let safeTokenCount = uf.varint <= 1_000_000_000 ? Int(uf.varint) : 0
                    switch (uf.number, uf.wireType) {
                    case (2, 0): freshInput = safeTokenCount
                    case (3, 0): outputTokens = safeTokenCount
                    case (5, 0): cacheReadTokens = safeTokenCount
                    case (7, 2):
                        if let s = String(data: uf.bytes, encoding: .utf8), !s.isEmpty {
                            responseId = s
                        }
                    case (9, 0): reasoningTokens = safeTokenCount
                    case (10, 0): visibleOutputTokens = safeTokenCount
                    default: break
                    }
                }
            case (11, 2): // TTFT google.protobuf.Duration
                ttftMs = parseProtoDurationMs(field.bytes)
            case (12, 2): // streaming duration google.protobuf.Duration
                streamMs = parseProtoDurationMs(field.bytes)
            case (17, 2): // call metadata (contains optional f3 error string)
                for cf in parseProtobufFields(field.bytes) {
                    if cf.number == 3 && cf.wireType == 2,
                       let s = String(data: cf.bytes, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                       !s.isEmpty {
                        nestedError = s
                    }
                }
            case (19, 2): // canonical model id (e.g. "gemini-4-neon", "claude-opus-4-6-thinking")
                if let s = String(data: field.bytes, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                    rawModel19 = s
                }
            case (20, 2): // string map<string, string>
                var k: String?
                var v: String?
                for mf in parseProtobufFields(field.bytes) {
                    if mf.number == 1 && mf.wireType == 2 { k = String(data: mf.bytes, encoding: .utf8) }
                    else if mf.number == 2 && mf.wireType == 2 { v = String(data: mf.bytes, encoding: .utf8) }
                }
                if k == "trajectory_source" { trajectorySource = v }
            case (21, 2): // display label (e.g. "Gemini 4 Neon (XHigh)")
                if let s = String(data: field.bytes, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                    displayLabel21 = s
                }
            default:
                break
            }
        }

        let effectiveError = topError ?? nestedError
        let (totalInput, inputOverflow) = max(0, freshInput).addingReportingOverflow(max(0, cacheReadTokens))
        let safeTotalInput = inputOverflow ? Int.max / 2 : totalInput
        if outputTokens == 0 && (reasoningTokens > 0 || visibleOutputTokens > 0) {
            let (outSum, outOverflow) = max(0, reasoningTokens).addingReportingOverflow(max(0, visibleOutputTokens))
            outputTokens = outOverflow ? Int.max / 2 : outSum
        }
        let durationMs = min(3_600_000, (ttftMs ?? 0) + (streamMs ?? 0))

        // Skip completely empty placeholder rows (no tokens, no error, no timing)
        guard safeTotalInput > 0 || outputTokens > 0 || effectiveError != nil || durationMs > 0 else {
            return nil
        }

        let (baseModel, effort, displayModel) = resolveModelAndEffort(rawModel19: rawModel19, displayLabel21: displayLabel21)
        let statusCode = classifyStatusCode(error: effectiveError)

        // Resolve exact timestamp: responseId match -> step index match -> DB mtime fallback
        var timestamp: Int64? = nil
        if let rid = responseId, let ts = responseTimestamps[rid] {
            timestamp = ts
        }
        if timestamp == nil {
            for si in stepIndices {
                if let ts = stepTimestamps[si] {
                    timestamp = ts
                    break
                }
            }
        }

        // If a DB inside ~/.gemini/antigravity/ explicitly declares CLI source, tag it as agy CLI
        let finalProvider: String
        let finalEndpoint: String
        if let src = trajectorySource?.uppercased(), src.contains("CLI") {
            finalProvider = "agy CLI"
            finalEndpoint = "agy-cli"
        } else {
            finalProvider = providerLabel
            finalEndpoint = endpointTag
        }

        let stableKey: String
        if let rid = responseId, !rid.isEmpty {
            stableKey = "resp|\(rid)"
        } else {
            stableKey = "row|\(dbId)#\(rowIdx)"
        }
        let stableUUID = deterministicUUID(from: stableKey)
        let finalTimestamp = timestamp ?? resolveFallback?(stableUUID, fallbackTimestamp) ?? fallbackTimestamp

        return UsageEvent(
            id: stableUUID,
            timestamp: finalTimestamp,
            model: displayModel,
            baseModel: baseModel,
            effort: effort,
            provider: finalProvider,
            account: nil,
            statusCode: statusCode,
            durationMs: durationMs,
            ttftMs: ttftMs,
            inputTokens: safeTotalInput,
            outputTokens: outputTokens,
            cacheReadTokens: cacheReadTokens,
            cacheWriteTokens: 0,
            reasoningTokens: min(reasoningTokens, outputTokens),
            endpoint: finalEndpoint,
            isStream: true,
            error: effectiveError.map { String($0.prefix(160)) }
        )
    }

    // MARK: - Model / Effort / Status Normalization

    static func resolveModelAndEffort(rawModel19: String?, displayLabel21: String?) -> (baseModel: String, effort: String?, modelString: String) {
        var effort: String? = nil
        if let label = displayLabel21 {
            let parsedLabel = UsageEvent.parseModelAndEffort(label)
            effort = parsedLabel.effort
        }

        var base: String
        if let m19 = rawModel19, !m19.isEmpty {
            let parsed = UsageEvent.parseModelAndEffort(m19)
            base = parsed.baseModel
            if effort == nil { effort = parsed.effort }
        } else if let label = displayLabel21, !label.isEmpty {
            let parsed = UsageEvent.parseModelAndEffort(label)
            base = normalizeDisplayLabelToSlug(parsed.baseModel)
        } else {
            base = "antigravity-unknown"
        }

        // Normalize Antigravity internal variant suffixes
        let lower = base.lowercased()
        if lower.hasSuffix("-thinking") {
            base = String(base.dropLast("-thinking".count))
        } else if lower.hasSuffix("-tiered") {
            base = String(base.dropLast("-tiered".count))
        } else if lower.hasSuffix("-control") {
            base = String(base.dropLast("-control".count))
        }
        switch base.lowercased() {
        case "gemini-4-helium": base = "gemini-helium"
        case "gemini-3.8-flash-n": base = "gemini-3.8-flash"
        case "gemini-3-flash-a": base = "gemini-3-flash"
        default: break
        }

        let modelStr = effort.map { "\(base) (\($0))" } ?? base
        return (base, effort, modelStr)
    }

    public static func normalizeDisplayLabelToSlug(_ label: String) -> String {
        let lower = label.lowercased().trimmingCharacters(in: .whitespacesAndNewlines)
        if lower.contains("orchestrator") {
            if lower.contains("neon") { return "gemini-pro-orchestrator-neon" }
            if lower.contains("argon") { return "gemini-pro-orchestrator-argon" }
            return "gemini-pro-orchestrator"
        }
        if lower.contains("gemini 4 neon") { return "gemini-4-neon" }
        if lower.contains("gemini 4 carbon") { return "gemini-4-carbon" }
        if lower.contains("gemini 4 helium") || lower.contains("gemini helium") { return "gemini-helium" }
        if lower.contains("gemini 4 hydrogen") { return "gemini-4-hydrogen" }
        if lower.contains("gemini 3 flash") { return "gemini-3-flash" }
        if lower.contains("claude opus 5.5") { return "claude-opus-5-5" }
        if lower.contains("claude sonnet 5.5") { return "claude-sonnet-5-5" }
        if lower.contains("claude opus 4.6") { return "claude-opus-4-6" }
        if lower.contains("claude sonnet 4.6") { return "claude-sonnet-4-6" }
        return lower
            .replacingOccurrences(of: " (thinking)", with: "")
            .replacingOccurrences(of: " ", with: "-")
    }

    private static func containsNumericCode(_ text: String, _ code: String) -> Bool {
        var searchRange = text.startIndex..<text.endIndex
        while let r = text.range(of: code, range: searchRange) {
            let beforeOK = (r.lowerBound == text.startIndex) || !text[text.index(before: r.lowerBound)].isASCII || !text[text.index(before: r.lowerBound)].isNumber
            let afterOK = (r.upperBound == text.endIndex) || !text[r.upperBound].isASCII || !text[r.upperBound].isNumber
            if beforeOK && afterOK { return true }
            searchRange = r.upperBound..<text.endIndex
        }
        return false
    }

    private static func classifyStatusCode(error: String?) -> Int {
        guard let err = error?.lowercased(), !err.isEmpty else { return 200 }
        if err.contains("context canceled") || err.contains("cancelled") || err.contains("canceled") {
            return 499
        }
        if containsNumericCode(err, "429") || err.contains("resource_exhausted") { return 429 }
        if containsNumericCode(err, "403") || err.contains("permission_denied") { return 403 }
        if containsNumericCode(err, "401") || err.contains("unauthenticated") { return 401 }
        if containsNumericCode(err, "404") || err.contains("not_found") { return 404 }
        if containsNumericCode(err, "503") || err.contains("unavailable") { return 503 }
        return 500
    }

    // MARK: - Lightweight Gen Error Extractor (used by PTY auto-rotate monitor)

    static func extractGenModelEffortAndError(from blob: Data) -> (baseModel: String?, effort: String?, error: String?) {
        let info = extractGenRowInfo(from: blob)
        return (info.baseModel, info.effort, info.error)
    }

    static func extractGenRowInfo(from blob: Data) -> (baseModel: String?, effort: String?, error: String?, stepIndices: [Int]) {
        var f1Data: Data?
        var topError: String?
        var stepIndices: [Int] = []
        for field in parseProtobufFields(blob) {
            switch (field.number, field.wireType) {
            case (1, 2):
                if f1Data == nil { f1Data = Data() }
                f1Data?.append(field.bytes)
            case (2, 2): stepIndices.append(contentsOf: decodePackedVarints(field.bytes))
            case (2, 0): stepIndices.append(Int(truncatingIfNeeded: field.varint))
            case (5, 2):
                if let s = String(data: field.bytes, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                    topError = s
                }
            default: break
            }
        }
        var rawModel19: String?
        var displayLabel21: String?
        var nestedError: String?
        if let f1 = f1Data {
            for field in parseProtobufFields(f1) {
                switch (field.number, field.wireType) {
                case (17, 2):
                    for cf in parseProtobufFields(field.bytes) {
                        if cf.number == 3 && cf.wireType == 2,
                           let s = String(data: cf.bytes, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines),
                           !s.isEmpty {
                            nestedError = s
                        }
                    }
                case (19, 2):
                    if let s = String(data: field.bytes, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                        rawModel19 = s
                    }
                case (21, 2):
                    if let s = String(data: field.bytes, encoding: .utf8)?.trimmingCharacters(in: .whitespacesAndNewlines), !s.isEmpty {
                        displayLabel21 = s
                    }
                default: break
                }
            }
        }
        var resolvedModel: String? = nil
        var resolvedEffort: String? = nil
        if rawModel19 != nil || displayLabel21 != nil {
            let resolved = resolveModelAndEffort(rawModel19: rawModel19, displayLabel21: displayLabel21)
            if resolved.baseModel != "antigravity-unknown" && !resolved.baseModel.isEmpty {
                resolvedModel = resolved.baseModel
                // Orchestrator variants encode tier in their slug and do not take an --effort flag
                if !resolved.baseModel.contains("orchestrator") {
                    resolvedEffort = resolved.effort
                }
            }
        }
        return (resolvedModel, resolvedEffort, topError ?? nestedError, stepIndices)
    }

    // MARK: - Low-Level Protobuf Primitives

    struct ProtoField {
        let number: Int
        let wireType: Int
        let varint: UInt64
        let bytes: Data
    }

    static func parseProtobufFields(_ data: Data) -> [ProtoField] {
        var fields: [ProtoField] = []
        let count = data.count
        var pos = 0

        data.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            while pos < count {
                guard let (tag, nextPos) = decodeVarint(ptr, count: count, pos: pos) else { break }
                pos = nextPos
                let fieldNum = Int(tag >> 3)
                let wireType = Int(tag & 7)
                guard fieldNum > 0 else { break }

                switch wireType {
                case 0: // varint
                    guard let (v, p2) = decodeVarint(ptr, count: count, pos: pos) else { return }
                    pos = p2
                    fields.append(ProtoField(number: fieldNum, wireType: 0, varint: v, bytes: Data()))
                case 1: // 64-bit fixed
                    guard pos + 8 <= count else { return }
                    pos += 8
                case 2: // length-delimited
                    guard let (lenU64, p2) = decodeVarint(ptr, count: count, pos: pos) else { return }
                    pos = p2
                    guard lenU64 <= UInt64(count - pos) else { return }
                    let len = Int(lenU64)
                    let slice = Data(bytes: ptr.advanced(by: pos), count: len)
                    pos += len
                    fields.append(ProtoField(number: fieldNum, wireType: 2, varint: 0, bytes: slice))
                case 5: // 32-bit fixed
                    guard pos + 4 <= count else { return }
                    pos += 4
                default:
                    return
                }
            }
        }
        return fields
    }

    private static func decodeVarint(_ ptr: UnsafePointer<UInt8>, count: Int, pos: Int) -> (UInt64, Int)? {
        var result: UInt64 = 0
        var shift: UInt64 = 0
        var i = pos
        while i < count && shift < 64 {
            let b = ptr[i]
            guard shift != 63 || b <= 0x01 else { return nil }
            i += 1
            result |= UInt64(b & 0x7F) << shift
            if (b & 0x80) == 0 {
                return (result, i)
            }
            shift += 7
        }
        return nil
    }

    private static func decodePackedVarints(_ data: Data) -> [Int] {
        var out: [Int] = []
        let count = data.count
        var pos = 0
        data.withUnsafeBytes { raw in
            guard let ptr = raw.bindMemory(to: UInt8.self).baseAddress else { return }
            while pos < count {
                guard let (v, nextPos) = decodeVarint(ptr, count: count, pos: pos) else { break }
                pos = nextPos
                out.append(Int(truncatingIfNeeded: v))
            }
        }
        return out
    }

    private static func parseProtoTimestampSeconds(_ data: Data) -> Int64? {
        for f in parseProtobufFields(data) {
            if f.number == 1 && f.wireType == 0 {
                let sec = Int64(bitPattern: f.varint)
                if sec > 1_600_000_000 && sec < 4_000_000_000 {
                    return sec
                }
            }
        }
        return nil
    }

    private static func parseProtoDurationMs(_ data: Data) -> Int? {
        var secs: Int64 = 0
        var nanos: Int64 = 0
        var found = false
        for f in parseProtobufFields(data) {
            if f.number == 1 && f.wireType == 0 {
                secs = Int64(bitPattern: f.varint)
                found = true
            } else if f.number == 2 && f.wireType == 0 {
                nanos = Int64(bitPattern: f.varint)
                found = true
            }
        }
        guard found, secs >= 0, secs < 3600, nanos >= 0, nanos < 1_000_000_000 else { return nil }
        let ms = secs * 1000 + nanos / 1_000_000
        return ms >= 0 && ms < 3_600_000 ? Int(ms) : nil
    }

    /// Deterministic FNV-1a 128-bit UUID so identical `agy` rows always map to the same SwiftUI `id`.
    private static func deterministicUUID(from key: String) -> UUID {
        var h1: UInt64 = 0xcbf29ce484222325
        var h2: UInt64 = 0x84222325cbf29ce4
        for b in key.utf8 {
            h1 ^= UInt64(b)
            h1 = h1 &* 0x100000001b3
            h2 ^= UInt64(b) &* 0x9e3779b97f4a7c15
            h2 = h2 &* 0x100000001b3
        }
        var bytes = [UInt8](repeating: 0, count: 16)
        for i in 0..<8 {
            bytes[i] = UInt8((h1 >> (i * 8)) & 0xFF)
            bytes[i + 8] = UInt8((h2 >> (i * 8)) & 0xFF)
        }
        bytes[6] = (bytes[6] & 0x0F) | 0x40
        bytes[8] = (bytes[8] & 0x3F) | 0x80
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3],
            bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11],
            bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }
}
