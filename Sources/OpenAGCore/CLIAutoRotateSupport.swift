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

    /// Returns `true` when `agy-pty` should exec the real `agy` directly with zero PTY wrapping.
    public static func shouldPassthrough(
        args: [String],
        isTTY: Bool,
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        if env["OPENAG_RAW"] == "1" || env["OPENAG_NO_PTY"] == "1" { return true }
        if !isTTY { return true }

        // Check flags anywhere in argv
        for arg in args {
            if passthroughFlags.contains(arg) { return true }
            if arg.hasPrefix("--print=") || arg.hasPrefix("--prompt=")
                || arg.hasPrefix("--input-format=") || arg.hasPrefix("--output-format=") {
                return true
            }
        }

        // First positional token that is a documented agy subcommand
        if let first = args.first, !first.hasPrefix("-"), passthroughSubcommands.contains(first.lowercased()) {
            return true
        }
        return false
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

    /// Builds arguments for seamlessly respawning `agy` inside the same PTY after an account switch.
    /// Preserves session options (`--model`, `--effort`, `--mode`, `--add-dir`, etc.) while replacing
    /// any previous resume/continue/initial-prompt flags cleanly.
    public static func buildResumeArguments(
        originalArgs: [String],
        conversationId: String?,
        autoContinuePrompt: String?
    ) -> [String] {
        var out: [String] = []
        var i = 0
        while i < originalArgs.count {
            let a = originalArgs[i]
            // Strip standalone continue flags
            if a == "-c" || a == "--continue" {
                i += 1
                continue
            }
            // Strip valued resume / initial-prompt flags (separate token)
            if a == "-r" || a == "--resume" || a == "--conversation"
                || a == "-i" || a == "--prompt-interactive" {
                i += (i + 1 < originalArgs.count ? 2 : 1)
                continue
            }
            // Strip valued resume / initial-prompt flags (`=` form)
            if a.hasPrefix("--resume=") || a.hasPrefix("--conversation=") || a.hasPrefix("-r=")
                || a.hasPrefix("--prompt-interactive=") || a.hasPrefix("-i=") {
                i += 1
                continue
            }
            out.append(a)
            i += 1
        }

        if let conv = conversationId?.trimmingCharacters(in: .whitespacesAndNewlines), !conv.isEmpty {
            out.append("--resume")
            out.append(conv)
        }
        if let prompt = autoContinuePrompt?.trimmingCharacters(in: .whitespacesAndNewlines), !prompt.isEmpty {
            out.append("-i")
            out.append(prompt)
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
}

// MARK: - Live Conversation SQLite Monitor (Read-Only)

public struct CLILatestGenRow: Equatable, Sendable {
    public let rowIdx: Int
    public let model: String?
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

    /// Detects the active conversation UUID modified after `sessionStart` (preferring DBs matching `cwd`).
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

        // If multiple conversations were touched concurrently (e.g. two terminal windows),
        // prefer the most recent one whose workspace metadata matches this terminal's `cwd`.
        if changed.count > 1 && !cwd.isEmpty {
            for item in changed.prefix(4) {
                if dbMatchesWorkspace(item.url, cwd: cwd) {
                    return item.id
                }
            }
        }
        return changed.first?.id
    }

    public static func dbMatchesWorkspace(_ dbURL: URL, cwd: String) -> Bool {
        guard !cwd.isEmpty else { return false }
        let needle = Data(cwd.utf8)
        for immutable in [false, true] {
            if let found = queryMatchesWorkspace(dbURL, needle: needle, immutable: immutable) {
                return found
            }
        }
        return false
    }

    private static func queryMatchesWorkspace(_ dbURL: URL, needle: Data, immutable: Bool) -> Bool? {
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
              let s = stmt else { return nil }
        defer { sqlite3_finalize(s) }

        while sqlite3_step(s) == SQLITE_ROW {
            if let ptr = sqlite3_column_blob(s, 0) {
                let len = Int(sqlite3_column_bytes(s, 0))
                if len > 0 {
                    let blob = Data(bytes: ptr, count: len)
                    if blob.range(of: needle) != nil {
                        return true
                    }
                }
            }
        }
        return false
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
            return CLILatestGenRow(rowIdx: idx, model: nil, error: nil)
        }
        let len = Int(sqlite3_column_bytes(s, 1))
        guard len > 0 else {
            return CLILatestGenRow(rowIdx: idx, model: nil, error: nil)
        }
        let blob = Data(bytes: ptr, count: len)
        let extracted = AntigravityCLIStatsReader.extractGenErrorAndModel(from: blob)
        return CLILatestGenRow(rowIdx: idx, model: extracted.model, error: extracted.error)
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
