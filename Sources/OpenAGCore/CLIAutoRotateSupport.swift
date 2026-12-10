import Foundation
import SQLite3

// MARK: - PTY Wrapper Argument Builder & Passthrough Rules

public enum CLIWrapperArgBuilder {
    public static let passthroughSubcommands: Set<String> = [
        "acp", "agent", "agents", "changelog", "conversations", "help",
        "install", "mcp", "mic-serve", "models", "plugin", "plugins",
        "remote-control", "update", "usage"
    ]

    public static let passthroughFlags: Set<String> = [
        "-p", "--print", "--prompt", "-h", "--help", "-v", "--version",
        "--input-format", "--output-format", "--json-schema", "--print-timeout"
    ]

    public static let valuedFlags: Set<String> = [
        "--add-dir", "--agent", "--conversation", "-r", "--resume", "--effort",
        "-i", "--prompt-interactive", "--input-format", "--json-schema",
        "--log-file", "--mode", "--model", "--output-format",
        "--print-timeout", "--project", "--settings", "-p", "--print", "--prompt"
    ]

    /// Returns `true` when `agy-pty` should exec the real `agy` directly with zero PTY wrapping.
    public static func shouldPassthrough(
        args: [String],
        isTTY: Bool,
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if env["OPENAG_RAW"] == "1" || env["OPENAG_NO_PTY"] == "1" { return true }
        if !isTTY { return true }

        var i = 0
        var checkedFirstPositional = false
        while i < args.count {
            let arg = args[i]
            if arg == "--" { break }
            if passthroughFlags.contains(arg) { return true }
            if arg.hasPrefix("-p=") || arg.hasPrefix("--print=") || arg.hasPrefix("--prompt=")
                || arg.hasPrefix("--input-format=") || arg.hasPrefix("--output-format=")
                || arg.hasPrefix("--print-timeout=") || arg.hasPrefix("--json-schema=") {
                return true
            }
            if valuedFlags.contains(arg) {
                i += 2
                continue
            }
            if !arg.hasPrefix("-") && !checkedFirstPositional {
                checkedFirstPositional = true
                if passthroughSubcommands.contains(arg.lowercased()) {
                    return true
                }
            }
            i += 1
        }
        return false
    }

    /// Extracts an explicit `--log-file` path from CLI arguments (if provided by the user).
    public static func extractLogFilePath(from args: [String]) -> String? {
        var i = 0
        while i < args.count {
            let a = args[i]
            if a == "--" { break }
            if a == "--log-file" {
                if i + 1 < args.count {
                    let v = args[i + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                    if !v.isEmpty { return v }
                }
                i += 2; continue
            }
            if a.hasPrefix("--log-file=") {
                let v = String(a.dropFirst("--log-file=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !v.isEmpty { return v }
            }
            i += 1
        }
        return nil
    }

    /// Extracts an explicit `--mode` value (`auto`, `plan`, `accept-edits`) from CLI arguments (if provided).
    public static func extractMode(from args: [String]) -> String? {
        var mode: String? = nil
        var i = 0
        while i < args.count {
            let a = args[i]
            if a == "--" { break }
            if a == "--mode" {
                if i + 1 < args.count {
                    let v = args[i + 1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !v.isEmpty && !v.hasPrefix("-") { mode = v }
                }
                i += 2; continue
            }
            if a.hasPrefix("--mode=") {
                let v = String(a.dropFirst("--mode=".count)).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !v.isEmpty { mode = v }
            }
            i += 1
        }
        return mode
    }

    /// Extracts an explicit conversation ID from `-r`, `--resume`, or `--conversation`.
    public static func extractExplicitConversationId(from args: [String]) -> String? {
        var i = 0
        while i < args.count {
            let a = args[i]
            if a == "-r" || a == "--resume" || a == "--conversation" {
                if i + 1 < args.count {
                    let val = args[i + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                    if !val.isEmpty && !val.hasPrefix("-") { return val }
                }
                i += 2
                continue
            }
            for prefix in ["--resume=", "--conversation=", "-r="] {
                if a.hasPrefix(prefix) {
                    let val = String(a.dropFirst(prefix.count)).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !val.isEmpty { return val }
                }
            }
            i += 1
        }
        return nil
    }

    /// Extracts explicit `--model` and `--effort` values from CLI arguments (if provided).
    public static func extractModelAndEffort(from args: [String]) -> (model: String?, effort: String?) {
        var model: String? = nil
        var effort: String? = nil
        var i = 0
        while i < args.count {
            let a = args[i]
            if a == "--model" {
                if i + 1 < args.count {
                    let v = args[i + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                    if !v.isEmpty && !v.hasPrefix("-") { model = v }
                }
                i += 2; continue
            }
            if a.hasPrefix("--model=") {
                let v = String(a.dropFirst("--model=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
                if !v.isEmpty { model = v }
                i += 1; continue
            }
            if a == "--effort" {
                if i + 1 < args.count {
                    let v = args[i + 1].trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                    if !v.isEmpty && !v.hasPrefix("-") { effort = v }
                }
                i += 2; continue
            }
            if a.hasPrefix("--effort=") {
                let v = String(a.dropFirst("--effort=".count)).trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                if !v.isEmpty { effort = v }
                i += 1; continue
            }
            i += 1
        }
        if let m = model, effort == nil {
            let parsed = UsageEvent.parseModelAndEffort(m)
            if let eff = parsed.effort {
                model = parsed.baseModel
                effort = eff
            }
        }
        return (model, effort)
    }

    /// Builds arguments for seamlessly respawning `agy` inside the same PTY after an account switch.
    /// Preserves session options (`--mode`, `--agent`, `--add-dir`, etc.), applies the live session's
    /// active `--model` / `--effort` / `--mode` so mid-session changes are never lost on resume, and
    /// replaces any previous resume/continue/initial-prompt flags cleanly without dropping `-c` or `-i`
    /// when `conversationId` is not yet known.
    public static func buildResumeArguments(
        originalArgs: [String],
        conversationId: String?,
        autoContinuePrompt: String?,
        overrideModel: String? = nil,
        overrideEffort: String? = nil,
        overrideMode: String? = nil,
        injectLogFilePath: String? = nil
    ) -> [String] {
        let cleanConv = conversationId?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasConv = (cleanConv?.isEmpty == false)
        let cleanPrompt = autoContinuePrompt?.trimmingCharacters(in: .whitespacesAndNewlines)
        let hasAutoPrompt = (cleanPrompt?.isEmpty == false)
        let cleanModel = overrideModel?.trimmingCharacters(in: .whitespacesAndNewlines)
        let cleanEffort = overrideEffort?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanMode = overrideMode?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        let cleanLog = injectLogFilePath?.trimmingCharacters(in: .whitespacesAndNewlines)

        let stripContinue = hasConv
        let stripInitialPrompt = hasConv || hasAutoPrompt
        let stripModel = (cleanModel?.isEmpty == false)
        let stripEffort = stripModel || (cleanEffort?.isEmpty == false)
        let stripMode = (cleanMode?.isEmpty == false)
        let userProvidedLogFile = extractLogFilePath(from: originalArgs) != nil

        var out: [String] = []
        var i = 0
        var afterDoubleDash = false
        while i < originalArgs.count {
            let a = originalArgs[i]
            if afterDoubleDash {
                out.append(a)
                i += 1
                continue
            }
            if a == "--" {
                afterDoubleDash = true
                out.append(a)
                i += 1
                continue
            }
            // Strip standalone continue / new-project flags only once resuming a known conversation
            if stripContinue && (a == "-c" || a == "--continue" || a == "--new-project") {
                i += 1
                continue
            }
            // Strip valued resume flags when replacing with tracked conversationId
            if hasConv && (a == "-r" || a == "--resume" || a == "--conversation") {
                i += (i + 1 < originalArgs.count ? 2 : 1)
                continue
            }
            if hasConv && (a.hasPrefix("--resume=") || a.hasPrefix("--conversation=") || a.hasPrefix("-r=")) {
                i += 1
                continue
            }
            // Strip initial interactive prompt only when resuming an existing conversation or injecting autoContinuePrompt
            if stripInitialPrompt && (a == "-i" || a == "--prompt-interactive") {
                i += (i + 1 < originalArgs.count ? 2 : 1)
                continue
            }
            if stripInitialPrompt && (a.hasPrefix("--prompt-interactive=") || a.hasPrefix("-i=")) {
                i += 1
                continue
            }
            if stripModel && a == "--model" {
                i += (i + 1 < originalArgs.count ? 2 : 1)
                continue
            }
            if stripModel && a.hasPrefix("--model=") {
                i += 1
                continue
            }
            if stripEffort && a == "--effort" {
                i += (i + 1 < originalArgs.count ? 2 : 1)
                continue
            }
            if stripEffort && a.hasPrefix("--effort=") {
                i += 1
                continue
            }
            if stripMode && a == "--mode" {
                i += (i + 1 < originalArgs.count ? 2 : 1)
                continue
            }
            if stripMode && a.hasPrefix("--mode=") {
                i += 1
                continue
            }
            out.append(a)
            i += 1
        }

        if let m = cleanModel, !m.isEmpty {
            out.append("--model")
            out.append(m)
            if let eff = cleanEffort, !eff.isEmpty, !m.lowercased().contains("orchestrator") {
                out.append("--effort")
                out.append(eff)
            }
        } else if let eff = cleanEffort, !eff.isEmpty {
            out.append("--effort")
            out.append(eff)
        }

        if let mode = cleanMode, !mode.isEmpty {
            out.append("--mode")
            out.append(mode)
        }

        if let conv = cleanConv, !conv.isEmpty {
            out.append("--resume")
            out.append(conv)
        }
        if let prompt = cleanPrompt, !prompt.isEmpty {
            out.append("-i")
            out.append(prompt)
        }
        if !userProvidedLogFile, let logPath = cleanLog, !logPath.isEmpty {
            out.append("--log-file")
            out.append(logPath)
        }
        return out
    }
}

// MARK: - Quota & Account Block Detection

public enum CLIAutoRotateTrigger: Equatable, Sendable {
    case quotaExhausted(resetHint: String?)
    case verificationRequired
}

public enum CLIQuotaErrorClassifier {
    /// Classifies an error string recorded in `agy`'s `gen_metadata` SQLite table.
    public static func classifyGenMetadataError(_ rawError: String) -> CLIAutoRotateTrigger? {
        let lower = rawError.lowercased()
        if lower.contains("context canceled") || lower.contains("canceled by user") {
            return nil
        }
        if lower.contains("permission_denied") || lower.contains("permissiondenied") || lower.contains("code 403") {
            if lower.contains("verify your account") {
                return .verificationRequired
            }
            return nil
        }
        if lower.contains("individual quota reached")
            || (lower.contains("resource_exhausted") && (lower.contains("quota") || lower.contains("resets in") || lower.contains("limit")))
            || (lower.contains("code 429") && (lower.contains("quota") || lower.contains("resets in"))) {
            return .quotaExhausted(resetHint: extractResetHint(from: rawError))
        }
        return nil
    }

    /// Strips CSI / OSC ANSI terminal escape sequences from PTY output before high-precision error matching.
    public static func stripANSI(_ input: String) -> String {
        var result = ""
        result.reserveCapacity(input.count)
        let bytes = Array(input.utf8)
        var i = 0
        while i < bytes.count {
            let b = bytes[i]
            if b == 0x1B { // ESC
                i += 1
                guard i < bytes.count else { break }
                let next = bytes[i]
                if next == 0x5B { // CSI: ESC [ ... final byte 0x40..0x7E
                    i += 1
                    while i < bytes.count && !(bytes[i] >= 0x40 && bytes[i] <= 0x7E) {
                        i += 1
                    }
                    if i < bytes.count { i += 1 }
                } else if next == 0x5D { // OSC: ESC ] ... BEL (0x07) or ST (ESC \)
                    i += 1
                    while i < bytes.count {
                        if bytes[i] == 0x07 {
                            i += 1
                            break
                        }
                        if bytes[i] == 0x1B && i + 1 < bytes.count && bytes[i + 1] == 0x5C {
                            i += 2
                            break
                        }
                        i += 1
                    }
                } else {
                    i += 1
                }
                continue
            }
            // Append valid UTF-8 scalar runs or printable ASCII
            if b < 0x80 {
                if b >= 0x20 || b == 0x0A || b == 0x09 {
                    result.append(Character(UnicodeScalar(b)))
                }
                i += 1
            } else {
                // Decode multi-byte UTF-8 sequence
                let start = i
                i += 1
                while i < bytes.count && (bytes[i] & 0xC0) == 0x80 {
                    i += 1
                }
                if let s = String(bytes: bytes[start..<i], encoding: .utf8) {
                    result.append(s)
                }
            }
        }
        return result
    }

    /// High-precision check on ANSI-stripped PTY output tail (secondary detector alongside SQLite `gen_metadata`).
    public static func classifyPTYOutput(_ ansiStrippedTail: String) -> CLIAutoRotateTrigger? {
        let lower = ansiStrippedTail.lowercased()
        if lower.contains("individual quota reached") {
            return .quotaExhausted(resetHint: extractResetHint(from: ansiStrippedTail))
        }
        if lower.contains("resource_exhausted (code 429)") && lower.contains("resets in") {
            return .quotaExhausted(resetHint: extractResetHint(from: ansiStrippedTail))
        }
        if lower.contains("permission_denied (code 403)") && lower.contains("verify your account to continue") {
            return .verificationRequired
        }
        return nil
    }

    public static func extractResetHint(from text: String) -> String? {
        let lower = text.lowercased()
        guard let range = lower.range(of: "resets in ") else { return nil }
        let suffix = text[range.upperBound...]
        var token = ""
        for ch in suffix {
            if ch == "." || ch == "\n" || ch == "\r" || ch == ")" { break }
            token.append(ch)
            if token.count >= 24 { break }
        }
        let cleaned = token.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    /// Detects active model & effort from `agy`'s bottom TUI status line (e.g. `auto · Gemini 4 Hydrogen · low`
    /// or `Claude Opus 5.5 · high`), catching in-session `/model` changes even before the next turn runs.
    public static func parseTUIStatusBarModelAndEffort(from ansiStrippedChunk: String) -> (model: String, effort: String?)? {
        let validEfforts = Set(["low", "medium", "high", "xhigh", "max"])
        let knownLabels: [(needle: String, slug: String, supportsEffort: Bool)] = [
            ("gemini 4 neon", "gemini-4-neon", true),
            ("gemini 4 carbon", "gemini-4-carbon", true),
            ("gemini 4 hydrogen", "gemini-4-hydrogen", true),
            ("gemini 3 flash", "gemini-3-flash", true),
            ("claude opus 5.5", "claude-opus-5-5", true),
            ("claude sonnet 5.5", "claude-sonnet-5-5", true),
            ("orchestrator (neon)", "gemini-pro-orchestrator-neon", false),
            ("orchestrator (carbon)", "gemini-pro-orchestrator", false),
            ("orchestrator (argon)", "gemini-pro-orchestrator-argon", false)
        ]

        // Scan lines bottom-up so the newest status bar wins
        for rawLine in ansiStrippedChunk.split(whereSeparator: \.isNewline).reversed() {
            let line = rawLine.trimmingCharacters(in: .whitespaces)
            guard line.contains("·") else { continue }
            // Split segments on middle dot `·`
            let parts = line.split(separator: "·").map { $0.trimmingCharacters(in: .whitespaces) }
            guard parts.count >= 2 else { continue }
            for idx in 0..<parts.count {
                let lowerPart = parts[idx].lowercased()
                for spec in knownLabels {
                    let exactOrSuffix: Bool
                    if lowerPart == spec.needle {
                        exactOrSuffix = true
                    } else if lowerPart.hasSuffix(spec.needle),
                              let prefixEnd = lowerPart.index(lowerPart.endIndex, offsetBy: -spec.needle.count, limitedBy: lowerPart.startIndex),
                              prefixEnd > lowerPart.startIndex,
                              lowerPart[lowerPart.index(before: prefixEnd)].isWhitespace {
                        exactOrSuffix = true
                    } else {
                        exactOrSuffix = false
                    }
                    guard exactOrSuffix else { continue }
                    var eff: String? = nil
                    if spec.supportsEffort, idx + 1 < parts.count {
                        let nextWord = parts[idx + 1].split(whereSeparator: \.isWhitespace).first.map(String.init)?.lowercased() ?? ""
                        if validEfforts.contains(nextWord) {
                            eff = nextWord
                        }
                    }
                    return (spec.slug, eff)
                }
            }
        }
        return nil
    }
}

// MARK: - Live Conversation SQLite Monitor (Read-Only)

public struct CLILatestGenRow: Equatable, Sendable {
    public let rowIdx: Int
    public let model: String?
    public let effort: String?
    public let error: String?
}

public enum CLIConversationMonitor {
    public static var defaultConversationsDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent(".gemini/antigravity-cli/conversations", isDirectory: true)
    }

    /// Captures latest modification timestamp (`max(dbMtime, walMtime)`) for every `.db` file in `conversationsDir`.
    public static func snapshotMtimes(in conversationsDir: URL = defaultConversationsDirectory) -> [String: TimeInterval] {
        let fm = FileManager.default
        guard let items = try? fm.contentsOfDirectory(
            at: conversationsDir,
            includingPropertiesForKeys: [.contentModificationDateKey],
            options: [.skipsHiddenFiles]
        ) else { return [:] }

        var map: [String: TimeInterval] = [:]
        for url in items where url.pathExtension.lowercased() == "db" {
            let id = url.deletingPathExtension().lastPathComponent
            map[id] = latestMtime(forDB: url)
        }
        return map
    }

    public static func latestMtime(forDB dbURL: URL) -> TimeInterval {
        let fm = FileManager.default
        let dbMtime = ((try? fm.attributesOfItem(atPath: dbURL.path))?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let walMtime = ((try? fm.attributesOfItem(atPath: dbURL.path + "-wal"))?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        return max(dbMtime, walMtime)
    }

    public static func fileFingerprint(forDB dbURL: URL) -> String {
        let fm = FileManager.default
        let dbAttrs = try? fm.attributesOfItem(atPath: dbURL.path)
        let walAttrs = try? fm.attributesOfItem(atPath: dbURL.path + "-wal")
        let dM = (dbAttrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let dS = (dbAttrs?[.size] as? NSNumber)?.uint64Value ?? 0
        let wM = (walAttrs?[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
        let wS = (walAttrs?[.size] as? NSNumber)?.uint64Value ?? 0
        return "\(dM):\(dS):\(wM):\(wS)"
    }

    /// Detects the active conversation UUID modified after `sessionStart` (enforcing `cwd` workspace matching
    /// even when only a single DB changed, so an idle terminal never hijacks another project's conversation).
    public static func detectActiveConversationId(
        in conversationsDir: URL = defaultConversationsDirectory,
        baselineMtimes: [String: TimeInterval],
        sessionStart: TimeInterval,
        cwd: String
    ) -> String? {
        let current = snapshotMtimes(in: conversationsDir)
        var changed: [(id: String, mtime: TimeInterval, url: URL)] = []
        for (id, mtime) in current {
            let prev = baselineMtimes[id] ?? 0
            if mtime > prev + 0.001 && mtime >= sessionStart - 1.0 {
                let url = conversationsDir.appendingPathComponent("\(id).db")
                changed.append((id, mtime, url))
            }
        }
        guard !changed.isEmpty else { return nil }
        changed.sort { $0.mtime > $1.mtime }

        guard !cwd.isEmpty else {
            return changed.first?.id
        }

        var unknownFallback: String? = nil
        for item in changed.prefix(6) {
            switch dbWorkspaceMatch(item.url, cwd: cwd) {
            case .matches:
                return item.id
            case .mismatches:
                continue
            case .unknown:
                if unknownFallback == nil {
                    unknownFallback = item.id
                }
            }
        }
        return unknownFallback
    }

    public enum WorkspaceMatch: Equatable, Sendable {
        case matches
        case mismatches
        case unknown
    }

    public static func dbMatchesWorkspace(_ dbURL: URL, cwd: String) -> Bool {
        dbWorkspaceMatch(dbURL, cwd: cwd) == .matches
    }

    public static func dbWorkspaceMatch(_ dbURL: URL, cwd: String) -> WorkspaceMatch {
        guard !cwd.isEmpty else { return .unknown }
        let needle = Data(cwd.utf8)
        for immutable in [false, true] {
            if let found = queryWorkspaceMatch(dbURL, needle: needle, immutable: immutable) {
                return found
            }
        }
        return .unknown
    }

    private static func queryWorkspaceMatch(_ dbURL: URL, needle: Data, immutable: Bool) -> WorkspaceMatch? {
        var db: OpaquePointer?
        let escaped = dbURL.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? dbURL.path
        let uri = immutable ? "file:\(escaped)?mode=ro&immutable=1" : "file:\(escaped)?mode=ro"
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let handle = db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle, 100)

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT data FROM trajectory_metadata_blob LIMIT 2", -1, &stmt, nil) == SQLITE_OK,
              let s = stmt else { return .unknown }
        defer { sqlite3_finalize(s) }

        var sawWorkspaceMetadata = false
        let pathMarkers: [Data] = [
            Data("file://".utf8),
            Data("/Users/".utf8),
            Data("/Volumes/".utf8),
            Data("/private/".utf8),
            Data("/tmp/".utf8),
            Data("/var/".utf8)
        ]

        while sqlite3_step(s) == SQLITE_ROW {
            if let ptr = sqlite3_column_blob(s, 0) {
                let len = Int(sqlite3_column_bytes(s, 0))
                if len > 0 {
                    let blob = Data(bytes: ptr, count: len)
                    if blob.range(of: needle) != nil {
                        return .matches
                    }
                    if pathMarkers.contains(where: { blob.range(of: $0) != nil }) {
                        sawWorkspaceMetadata = true
                    }
                }
            }
        }
        return sawWorkspaceMetadata ? .mismatches : .unknown
    }

    /// Reads ONLY the newest row of `gen_metadata` from `dbURL` (read-only, WAL-aware).
    public static func latestGenRow(in dbURL: URL) -> CLILatestGenRow? {
        for immutable in [false, true] {
            if let row = queryLatestGenRow(dbURL, immutable: immutable) {
                return row
            }
        }
        return nil
    }

    private static func queryLatestGenRow(_ dbURL: URL, immutable: Bool) -> CLILatestGenRow? {
        var db: OpaquePointer?
        let escaped = dbURL.path.addingPercentEncoding(withAllowedCharacters: .urlPathAllowed) ?? dbURL.path
        let uri = immutable ? "file:\(escaped)?mode=ro&immutable=1" : "file:\(escaped)?mode=ro"
        guard sqlite3_open_v2(uri, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_URI | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let handle = db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle, 100)

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT idx, data FROM gen_metadata ORDER BY idx DESC LIMIT 1", -1, &stmt, nil) == SQLITE_OK,
              let s = stmt else { return nil }
        defer { sqlite3_finalize(s) }

        guard sqlite3_step(s) == SQLITE_ROW else { return nil }
        let idx = Int(sqlite3_column_int64(s, 0))
        guard let ptr = sqlite3_column_blob(s, 1) else {
            return CLILatestGenRow(rowIdx: idx, model: nil, effort: nil, error: nil)
        }
        let len = Int(sqlite3_column_bytes(s, 1))
        guard len > 0 else {
            return CLILatestGenRow(rowIdx: idx, model: nil, effort: nil, error: nil)
        }
        let blob = Data(bytes: ptr, count: len)
        let extracted = AntigravityCLIStatsReader.extractGenModelEffortAndError(from: blob)
        return CLILatestGenRow(rowIdx: idx, model: extracted.baseModel, effort: extracted.effort, error: extracted.error)
    }
}

// MARK: - Streaming UTF-8 Boundary Decoder

/// Decodes arbitrary byte chunks (e.g. fixed-size PTY reads) without dropping chunks when a
/// multi-byte UTF-8 sequence (Cyrillic, box-drawing `─`, middle dot `·`, emoji) splits across reads.
public struct UTF8ChunkAccumulator: Sendable {
    private var pending: [UInt8] = []

    public init() {}

    public mutating func decode(_ bytes: ArraySlice<UInt8>) -> String {
        guard !bytes.isEmpty || !pending.isEmpty else { return "" }
        var combined: [UInt8]
        if pending.isEmpty {
            combined = Array(bytes)
        } else {
            combined = pending
            combined.append(contentsOf: bytes)
            pending.removeAll(keepingCapacity: true)
        }
        guard !combined.isEmpty else { return "" }

        // Walk back across up to 3 trailing continuation bytes (10xxxxxx) to inspect the lead byte.
        var idx = combined.count - 1
        var continuations = 0
        while idx > 0 && (combined[idx] & 0xC0) == 0x80 && continuations < 3 {
            idx -= 1
            continuations += 1
        }

        let lead = combined[idx]
        let expectedLen: Int
        if lead < 0x80 {
            expectedLen = 1
        } else if (lead & 0xE0) == 0xC0 {
            expectedLen = 2
        } else if (lead & 0xF0) == 0xE0 {
            expectedLen = 3
        } else if (lead & 0xF8) == 0xF0 {
            expectedLen = 4
        } else {
            expectedLen = 1
        }

        let available = combined.count - idx
        if available < expectedLen {
            pending = Array(combined[idx...])
            return idx > 0 ? String(decoding: combined[..<idx], as: UTF8.self) : ""
        }
        return String(decoding: combined, as: UTF8.self)
    }

    public mutating func flush() -> String {
        guard !pending.isEmpty else { return "" }
        let s = String(decoding: pending, as: UTF8.self)
        pending.removeAll(keepingCapacity: false)
        return s
    }
}

// MARK: - Per-Process agy --log-file Monitor

public struct CLILogSignals: Equatable, Sendable {
    public var conversationId: String? = nil
    public var authenticatedEmail: String? = nil
    public var model: String? = nil
    public var effort: String? = nil
    public var cycleMode: String? = nil

    public init(
        conversationId: String? = nil,
        authenticatedEmail: String? = nil,
        model: String? = nil,
        effort: String? = nil,
        cycleMode: String? = nil
    ) {
        self.conversationId = conversationId
        self.authenticatedEmail = authenticatedEmail
        self.model = model
        self.effort = effort
        self.cycleMode = cycleMode
    }
}

public enum CLILogMonitor {
    private static let validCycleModes: Set<String> = ["auto", "plan", "accept-edits"]

    /// Parses lines emitted by `agy --log-file` into isolated per-process session signals.
    /// Captures root conversation IDs (`Streaming/Resuming/Created conversation <uuid>`), OAuth email,
    /// live `/model` overrides, and `Shift+Tab` cycle-mode transitions without cross-talk from
    /// subagents or other terminals.
    public static func parseLogChunk(_ chunk: String) -> CLILogSignals {
        var out = CLILogSignals()
        for rawLine in chunk.split(whereSeparator: \.isNewline) {
            let line = String(rawLine)

            // 1. Root conversation ID
            for marker in ["Streaming conversation ", "Resuming conversation ", "Created conversation "] {
                if let r = line.range(of: marker) {
                    let rest = line[r.upperBound...]
                    if let token = rest.split(whereSeparator: \.isWhitespace).first {
                        let cleaned = String(token).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:)\"'"))
                        if isUUID(cleaned) {
                            out.conversationId = cleaned.lowercased()
                        }
                    }
                }
            }

            // 2. Authenticated OAuth email
            if let r = line.range(of: "authenticated successfully as ") {
                let rest = line[r.upperBound...]
                if let token = rest.split(whereSeparator: \.isWhitespace).first {
                    let email = String(token).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:)\"'"))
                    if email.contains("@") && !email.contains(" ") {
                        out.authenticatedEmail = email
                    }
                }
            }

            // 3. Live model/effort selection override
            if line.contains("Propagating selected model override to backend"),
               let r = line.range(of: "label=\"") {
                let after = line[r.upperBound...]
                if let endQuote = after.firstIndex(of: "\"") {
                    let label = String(after[..<endQuote]).trimmingCharacters(in: .whitespacesAndNewlines)
                    if !label.isEmpty {
                        let parsed = UsageEvent.parseModelAndEffort(label)
                        let slug = AntigravityCLIStatsReader.normalizeDisplayLabelToSlug(parsed.baseModel)
                        if !slug.isEmpty {
                            out.model = slug
                            out.effort = slug.contains("orchestrator") ? nil : parsed.effort
                        }
                    }
                }
            }

            // 4. Live execution mode change (Shift+Tab)
            if let r = line.range(of: "SetCycleMode called:") {
                let rest = line[r.upperBound...].trimmingCharacters(in: .whitespaces)
                if let token = rest.split(whereSeparator: \.isWhitespace).first {
                    let mode = String(token).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:)\"'")).lowercased()
                    if validCycleModes.contains(mode) {
                        out.cycleMode = mode
                    }
                }
            }
        }
        return out
    }

    public static func isUUID(_ value: String) -> Bool {
        guard value.count == 36 else { return false }
        for (idx, ch) in value.enumerated() {
            if idx == 8 || idx == 13 || idx == 18 || idx == 23 {
                if ch != "-" { return false }
            } else if !ch.isHexDigit {
                return false
            }
        }
        return true
    }
}

/// Incremental read-only tailer for a single `agy --log-file` path.
public final class CLILogFileTailer {
    public let url: URL
    private var offset: UInt64 = 0
    private var remainder = Data()

    public init(url: URL, startAtEnd: Bool = false) {
        self.url = url
        if startAtEnd,
           let attrs = try? FileManager.default.attributesOfItem(atPath: url.path),
           let size = (attrs[.size] as? NSNumber)?.uint64Value {
            self.offset = size
        }
    }

    public func poll() -> CLILogSignals? {
        guard let fh = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? fh.close() }

        let fileSize: UInt64
        do {
            fileSize = try fh.seekToEnd()
        } catch {
            return nil
        }
        if fileSize < offset {
            // File was truncated/rotated
            offset = 0
            remainder.removeAll(keepingCapacity: false)
        }
        guard fileSize > offset else { return nil }
        do {
            try fh.seek(toOffset: offset)
        } catch {
            return nil
        }
        let maxRead = min(Int(fileSize - offset), 512 * 1024)
        guard maxRead > 0, let chunk = try? fh.read(upToCount: maxRead), !chunk.isEmpty else {
            return nil
        }
        offset += UInt64(chunk.count)

        var combined = remainder
        combined.append(chunk)
        remainder.removeAll(keepingCapacity: true)

        guard let lastNL = combined.lastIndex(of: 0x0A) else {
            // Cap partial line buffer to avoid unbounded growth
            if combined.count < 64 * 1024 {
                remainder = combined
            }
            return nil
        }
        let completeSlice = combined[...lastNL]
        if combined.index(after: lastNL) < combined.endIndex {
            remainder = Data(combined[combined.index(after: lastNL)...])
        }
        let text = String(decoding: completeSlice, as: UTF8.self)
        let signals = CLILogMonitor.parseLogChunk(text)
        if signals == CLILogSignals() { return nil }
        return signals
    }
}

// MARK: - Shell Wrapper Installer & Darwin Sync Notification

public enum CLIShellWrapperInstaller {
    public static let darwinAccountChangedNotification = "com.nelkio.openagmanager.cliAccountChanged"
    public static let defaultHelperPath = "/Applications/Open AGManager.app/Contents/Helpers/agy-pty"
    public static let markerStart = "# >>> Open AGManager Auto-Rotate Wrapper >>>"
    public static let markerEnd = "# <<< Open AGManager Auto-Rotate Wrapper <<<"

    public static var defaultRCFile: URL {
        let home = FileManager.default.homeDirectoryForCurrentUser
        let shell = ProcessInfo.processInfo.environment["SHELL"]?.lowercased() ?? ""
        if shell.contains("bash") {
            let bashrc = home.appendingPathComponent(".bashrc")
            return FileManager.default.fileExists(atPath: bashrc.path)
                ? bashrc
                : home.appendingPathComponent(".bash_profile")
        }
        return home.appendingPathComponent(".zshrc")
    }

    public static var defaultLocalBinDirectory: URL {
        FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent(".local/bin", isDirectory: true)
    }

    public static func shellSnippet(helperPath: String = defaultHelperPath) -> String {
        let escaped = helperPath.replacingOccurrences(of: "\"", with: "\\\"")
        return """
        \(markerStart)
        agy() {
          if [ -x "\(escaped)" ] && [ "${OPENAG_RAW:-0}" != "1" ]; then
            "\(escaped)" "$@"
          else
            command agy "$@"
          fi
        }
        \(markerEnd)
        """
    }

    public static func isShellIntegrationInstalled(rcFile: URL = defaultRCFile) -> Bool {
        guard let text = try? String(contentsOf: rcFile, encoding: .utf8) else { return false }
        return text.contains(markerStart) && text.contains(markerEnd)
    }

    public static func install(
        helperPath: String = defaultHelperPath,
        rcFile: URL = defaultRCFile,
        localBinDir: URL = defaultLocalBinDirectory
    ) throws {
        let fm = FileManager.default
        // 1. Create / update ~/.local/bin/agy-auto symlink for direct invocation
        try fm.createDirectory(at: localBinDir, withIntermediateDirectories: true)
        let linkURL = localBinDir.appendingPathComponent("agy-auto")
        if fm.fileExists(atPath: linkURL.path) || (try? fm.attributesOfItem(atPath: linkURL.path)) != nil {
            try? fm.removeItem(at: linkURL)
        }
        try fm.createSymbolicLink(atPath: linkURL.path, withDestinationPath: helperPath)

        // 2. Idempotently write or replace our marker block in rcFile
        let existing = (try? String(contentsOf: rcFile, encoding: .utf8)) ?? ""
        let stripped = removeMarkerBlock(from: existing)
        let block = shellSnippet(helperPath: helperPath)
        let separator = stripped.isEmpty ? "" : (stripped.hasSuffix("\n\n") ? "" : (stripped.hasSuffix("\n") ? "\n" : "\n\n"))
        let updated = stripped + separator + block + "\n"
        try SystemOps.atomicReplace(path: rcFile.path, data: Data(updated.utf8), mode: 0o644)
    }

    public static func uninstall(
        rcFile: URL = defaultRCFile,
        localBinDir: URL = defaultLocalBinDirectory
    ) throws {
        let fm = FileManager.default
        let linkURL = localBinDir.appendingPathComponent("agy-auto")
        if (try? fm.attributesOfItem(atPath: linkURL.path)) != nil {
            try? fm.removeItem(at: linkURL)
        }
        guard let existing = try? String(contentsOf: rcFile, encoding: .utf8),
              existing.contains(markerStart) else {
            return
        }
        let cleaned = removeMarkerBlock(from: existing)
        try SystemOps.atomicReplace(path: rcFile.path, data: Data(cleaned.utf8), mode: 0o644)
    }

    private static func removeMarkerBlock(from text: String) -> String {
        guard let startRange = text.range(of: markerStart),
              let endRange = text.range(of: markerEnd, range: startRange.upperBound..<text.endIndex) else {
            return text
        }
        var lower = startRange.lowerBound
        while lower > text.startIndex {
            let prev = text.index(before: lower)
            if text[prev] == "\n" {
                lower = prev
            } else {
                break
            }
        }
        var upper = endRange.upperBound
        while upper < text.endIndex && text[upper] == "\n" {
            upper = text.index(after: upper)
        }
        var result = text
        result.removeSubrange(lower..<upper)
        if !result.isEmpty && !result.hasSuffix("\n") {
            result.append("\n")
        }
        return result
    }

    public static func postAccountChangedNotification() {
        let center = CFNotificationCenterGetDarwinNotifyCenter()
        CFNotificationCenterPostNotification(
            center,
            CFNotificationName(darwinAccountChangedNotification as CFString),
            nil,
            nil,
            true
        )
    }
}
