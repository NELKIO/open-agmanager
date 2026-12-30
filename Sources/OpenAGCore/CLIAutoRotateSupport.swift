import Darwin
import Foundation
import SQLite3

/// Process-lifetime descriptors. The signal handler only writes a byte to the published write end.
public struct CLISignalPipe: Sendable {
    public let readFD: Int32
    public let writeFD: Int32

    public init() throws {
        var pair: [Int32] = [-1, -1]
        guard pipe(&pair) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        // Never let a closed stdio slot turn into the signal channel.
        guard pair.allSatisfy({ $0 > STDERR_FILENO }) else {
            close(pair[0]); close(pair[1]); throw POSIXError(.EBADF)
        }
        for fd in pair {
            let flags = fcntl(fd, F_GETFL)
            guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0,
                  fcntl(fd, F_SETFD, FD_CLOEXEC) == 0 else {
                let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                close(pair[0]); close(pair[1]); throw error
            }
        }
        readFD = pair[0]
        writeFD = pair[1]
    }

    public func pending(timeoutMS: Int32 = 0) -> Bool {
        var descriptor = pollfd(fd: readFD, events: Int16(POLLIN), revents: 0)
        while poll(&descriptor, 1, timeoutMS) < 0 {
            if errno != EINTR { return true }
        }
        return descriptor.revents != 0
    }

    public func readSignal() -> Int32? {
        var byte: UInt8 = 0
        while true {
            let n = Darwin.read(readFD, &byte, 1)
            if n == 1 { return Int32(byte) }
            if n < 0 && errno == EINTR { continue }
            return nil
        }
    }
}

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
        "--log-file", "--mode", "--model", "-m", "--output-format",
        "--print-timeout", "--project", "--settings", "-p", "--print", "--prompt"
    ]

    /// Returns `true` when `agy-pty` should supervise `agy` with inherited stdio rather than a PTY.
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

    public static func hasPromptFlag(_ args: [String]) -> Bool {
        var i = 0
        while i < args.count, args[i] != "--" {
            let flag = args[i].prefix { $0 != "=" }
            if flag == "-p" || flag == "--print" || flag == "--prompt" || flag == "-i" || flag == "--prompt-interactive" { return true }
            i += valuedFlags.contains(args[i]) ? 2 : 1
        }
        return false
    }

    /// Extracts an explicit `--log-file` path from CLI arguments (if provided by the user),
    /// skipping values belonging to other valued flags (such as `-p "--log-file=/tmp/fake"`).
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
            if valuedFlags.contains(a) {
                i += 2
                continue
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
            i += valuedFlags.contains(a) ? 2 : 1
        }
        return mode
    }

    /// Extracts an explicit conversation ID from `-r`, `--resume`, or `--conversation`.
    public static func extractExplicitConversationId(from args: [String]) -> String? {
        var i = 0
        while i < args.count {
            let a = args[i]
            if a == "--" { break }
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
            i += valuedFlags.contains(a) ? 2 : 1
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
            if a == "--" { break }
            if a == "--model" || a == "-m" {
                if i + 1 < args.count {
                    let v = args[i + 1].trimmingCharacters(in: .whitespacesAndNewlines)
                    if !v.isEmpty && !v.hasPrefix("-") { model = v }
                }
                i += 2; continue
            }
            if a.hasPrefix("--model=") || a.hasPrefix("-m=") {
                let v = String(a.dropFirst(a.hasPrefix("-m=") ? 3 : "--model=".count)).trimmingCharacters(in: .whitespacesAndNewlines)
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
            i += valuedFlags.contains(a) ? 2 : 1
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
        while i < originalArgs.count {
            let a = originalArgs[i]
            if a == "--" { break }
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
            if stripModel && (a == "--model" || a == "-m") {
                i += (i + 1 < originalArgs.count ? 2 : 1)
                continue
            }
            if stripModel && (a.hasPrefix("--model=") || a.hasPrefix("-m=")) {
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
            if valuedFlags.contains(a), i < originalArgs.count {
                out.append(originalArgs[i])
                i += 1
            }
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
        out.append(contentsOf: originalArgs[i...])
        return out
    }
}

// MARK: - Quota & Account Block Detection

public enum CLIAutoRotateTrigger: Equatable, Sendable {
    case quotaExhausted(resetHint: String?)
    case verificationRequired
}

/// Stateful ANSI/VT100 escape sequence stripper that safely handles CSI, OSC, DCS, APC, PM, SOS,
/// and charset designation sequences split across arbitrary PTY chunk boundaries.
public struct ANSIStreamStripper: Sendable {
    private enum State: Sendable {
        case normal
        case esc
        case csi
        case osc
        case oscEsc
        case stString
        case stStringEsc
        case escIntermediate
    }

    private var state: State = .normal
    private var pendingCR = false
    private var atLineStart = true

    public init() {}

    public mutating func reset() {
        state = .normal
        pendingCR = false
        atLineStart = true
    }

    public mutating func strip(_ input: String) -> String {
        guard !input.isEmpty else { return "" }
        var result = ""
        result.reserveCapacity(input.count)
        let bytes = Array(input.utf8)
        var i = 0

        while i < bytes.count {
            let b = bytes[i]
            if pendingCR {
                pendingCR = false
                if b != 0x0A && !atLineStart {
                    result.append("\n")
                    atLineStart = true
                }
            }

            switch state {
            case .normal:
                if b == 0x1B {
                    state = .esc
                    i += 1
                    continue
                }
                if b == 0x0D {
                    pendingCR = true
                    i += 1
                    continue
                }
                if b < 0x80 {
                    if b >= 0x20 || b == 0x0A || b == 0x09 {
                        result.append(Character(UnicodeScalar(b)))
                        atLineStart = b == 0x0A
                    }
                    i += 1
                } else {
                    let start = i
                    i += 1
                    while i < bytes.count && (bytes[i] & 0xC0) == 0x80 {
                        i += 1
                    }
                    if let s = String(bytes: bytes[start..<i], encoding: .utf8) {
                        result.append(s)
                        atLineStart = false
                    }
                }

            case .esc:
                if b == 0x5B { // CSI: ESC [
                    state = .csi
                } else if b == 0x5D { // OSC: ESC ]
                    state = .osc
                } else if b == 0x50 || b == 0x5F || b == 0x5E || b == 0x58 { // DCS/APC/PM/SOS
                    state = .stString
                } else if (0x20...0x2F).contains(b) {
                    state = .escIntermediate
                } else if b != 0x1B {
                    state = .normal
                }
                i += 1

            case .escIntermediate:
                if b == 0x1B {
                    state = .esc
                } else if (0x30...0x7E).contains(b) {
                    state = .normal
                }
                i += 1

            case .csi:
                if b >= 0x40 && b <= 0x7E {
                    state = .normal
                    // Cursor positioning / vertical movement / clear-screen separate TUI rows
                    if b == 0x48 || b == 0x66 || b == 0x41 || b == 0x42
                        || b == 0x45 || b == 0x46 || b == 0x4A {
                        if !atLineStart {
                            result.append("\n")
                            atLineStart = true
                        }
                    }
                } else if b == 0x1B {
                    state = .esc
                }
                i += 1

            case .osc:
                if b == 0x07 {
                    state = .normal
                } else if b == 0x1B {
                    state = .oscEsc
                }
                i += 1

            case .oscEsc:
                if b == 0x5C || b == 0x07 { // ST or BEL
                    state = .normal
                } else if b == 0x1B {
                    state = .oscEsc
                } else {
                    state = .osc
                }
                i += 1

            case .stString:
                if b == 0x1B {
                    state = .stStringEsc
                }
                i += 1

            case .stStringEsc:
                if b == 0x5C {
                    state = .normal
                } else if b == 0x1B {
                    state = .stStringEsc
                } else {
                    state = .stString
                }
                i += 1
            }
        }
        return result
    }
}

public enum CLIQuotaErrorClassifier {
    private static func isRequestLimit(_ normalized: String) -> Bool {
        let markers = ["input token", "context length", "context window", "maximum context", "context limit",
                       "request size", "request too large", "payload size", "payload too large", "prompt too long",
                       "token limit", "too many tokens", "max tokens", "request exceeds", "contextlength"]
        return markers.contains(where: normalized.contains)
    }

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
        let normalized = lower.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")
        guard !isRequestLimit(normalized) else { return nil }
        let exhausted = normalized.contains("resource exhausted") || normalized.contains("code 429") || normalized.contains("http 429")
        let detail = ["quota exceeded", "quota reached", "quota exhausted", "quotafailure", "quota failure",
                      "quota limit", "quota metric", "quota has been exhausted", "resets in ", "quota reset"]
        if normalized.contains("individual quota reached") || (exhausted && detail.contains(where: normalized.contains)) {
            return .quotaExhausted(resetHint: extractResetHint(from: rawError))
        }
        return nil
    }

    /// Strips CSI / OSC / DCS / APC / charset ANSI terminal escape sequences from PTY output before high-precision error matching.
    /// Converts cursor-movement/screen-clear CSI codes (`H`, `f`, `A`, `B`, `E`, `F`, `J`) and lone `\r`
    /// into line breaks so TUI screen rows remain cleanly separated.
    public static func stripANSI(_ input: String) -> String {
        var stripper = ANSIStreamStripper()
        return stripper.strip(input)
    }

    public struct PTYQuotaMatch: Equatable, Sendable {
        public let trigger: CLIAutoRotateTrigger
        public let errorId: String?

        public init(trigger: CLIAutoRotateTrigger, errorId: String? = nil) {
            self.trigger = trigger
            self.errorId = errorId
        }
    }

    /// High-precision check on ANSI-stripped PTY output tail (secondary detector alongside SQLite `gen_metadata`).
    /// Strictly matches genuine `agy` error banner lines and rejects quoted prose, code, or Open AGManager's own notices.
    public static func classifyPTYOutput(_ ansiStrippedTail: String) -> CLIAutoRotateTrigger? {
        classifyPTYOutputDetailed(ansiStrippedTail)?.trigger
    }

    public static func classifyPTYOutputDetailed(_ ansiStrippedTail: String) -> PTYQuotaMatch? {
        let rawLines = ansiStrippedTail.split(whereSeparator: \.isNewline).map(String.init)
        for idx in rawLines.indices.reversed() {
            let line = rawLines[idx].trimmingCharacters(in: .whitespacesAndNewlines)
            guard !line.isEmpty else { continue }
            // Ignore our own Open AGManager notices and code/quoted prose mentioning error strings
            if line.contains("Open AGManager") || line.contains("\"") || line.contains("'") || line.contains("`") {
                continue
            }
            // Variation selectors can join the preceding glyph into a single Character.
            let bannerLower = String(line.unicodeScalars.drop(while: { scalar in
                scalar.properties.isWhitespace || "⚠\u{FE0F}✖✕❌!•│┃⎿".unicodeScalars.contains(scalar)
            })).lowercased()

            // Combine up to 2 continuation lines (e.g. narrow terminal wrap) excluding quoted prose / our own notices
            let windowUpper = min(rawLines.count, idx + 3)
            var wrappedParts = [line]
            for j in (idx + 1)..<windowUpper {
                let cont = rawLines[j].trimmingCharacters(in: .whitespacesAndNewlines)
                if cont.isEmpty || cont.contains("Open AGManager") || cont.contains("\"") || cont.contains("'") || cont.contains("`") {
                    break
                }
                wrappedParts.append(cont)
            }
            let wrappedBlock = wrappedParts.joined(separator: " ")
            let wrappedLower = wrappedBlock.lowercased()

            let matchedTrigger: CLIAutoRotateTrigger?
            if bannerLower.hasPrefix("resource_exhausted (code 429)")
                && (wrappedLower.contains("individual quota reached") || wrappedLower.contains("resets in ")) {
                matchedTrigger = .quotaExhausted(resetHint: extractResetHint(from: wrappedBlock))
            } else if bannerLower.hasPrefix("individual quota reached")
                        && (wrappedLower.contains("please upgrade your subscription") || wrappedLower.contains("resets in ")) {
                matchedTrigger = .quotaExhausted(resetHint: extractResetHint(from: wrappedBlock))
            } else if bannerLower.hasPrefix("permission_denied (code 403)")
                        && wrappedLower.contains("verify your account to continue") {
                matchedTrigger = .verificationRequired
            } else if bannerLower.hasPrefix("verify your account to continue") && line.unicodeScalars.contains("\u{26A0}") {
                matchedTrigger = .verificationRequired
            } else {
                matchedTrigger = nil
            }

            if let trigger = matchedTrigger {
                if case .quotaExhausted = trigger,
                   isRequestLimit(wrappedLower.replacingOccurrences(of: "_", with: " ").replacingOccurrences(of: "-", with: " ")) {
                    continue
                }
                // Look ahead up to 4 lines for `Error ID: <id>` so the same error can never re-trigger on redraw
                var errorId: String? = nil
                let upper = min(rawLines.count, idx + 5)
                for j in (idx + 1)..<upper {
                    if let eid = extractErrorId(from: rawLines[j]) {
                        errorId = eid
                        break
                    }
                }
                return PTYQuotaMatch(trigger: trigger, errorId: errorId)
            }
        }
        return nil
    }

    public static func extractErrorId(from line: String) -> String? {
        guard let range = line.range(of: "error id:", options: .caseInsensitive) else { return nil }
        let rest = line[range.upperBound...].trimmingCharacters(in: .whitespacesAndNewlines)
        guard let token = rest.split(whereSeparator: \.isWhitespace).first else { return nil }
        let cleaned = String(token).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:)\"'"))
        guard cleaned.count >= 8 else { return nil }
        return cleaned
    }

    public static func extractResetHint(from text: String) -> String? {
        guard let range = text.range(of: "resets in ", options: .caseInsensitive) else { return nil }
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
        let validEfforts = Set(["low", "medium", "high", "xhigh", "max", "ultra", "persistent"])
        let knownLabels: [(needle: String, slug: String, supportsEffort: Bool)] = [
            ("gemini 4 neon", "gemini-4-neon", true),
            ("gemini 4 carbon", "gemini-4-carbon", true),
            ("gemini 4 helium", "gemini-helium", true),
            ("gemini helium", "gemini-helium", true),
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
            // Reject code lines, quoted prose, and Open AGManager's own rotation notices
            if line.contains("Open AGManager") || line.hasPrefix("↻") || line.unicodeScalars.first == "\u{26A0}"
                || line.contains("\"") || line.contains("'") || line.contains("`")
                || line.contains("=") || line.contains(";") || line.contains("{") || line.contains("}") {
                continue
            }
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
    public let timestamp: Int64?

    public init(rowIdx: Int, model: String?, effort: String?, error: String?, timestamp: Int64? = nil) {
        self.rowIdx = rowIdx
        self.model = model
        self.effort = effort
        self.error = error
        self.timestamp = timestamp
    }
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

    private static func statMeta(path: String) -> (sec: Int, nsec: Int, size: Int64, ino: UInt64)? {
        var st = stat()
        guard lstat(path, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { return nil }
        return (st.st_mtimespec.tv_sec, st.st_mtimespec.tv_nsec, st.st_size, st.st_ino)
    }

    private static func sqliteChangeCounter(path: String) -> UInt32 {
        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else { return 0 }
        defer { close(fd) }
        var buf = [UInt8](repeating: 0, count: 4)
        let n = pread(fd, &buf, 4, 24)
        guard n == 4 else { return 0 }
        return (UInt32(buf[0]) << 24) | (UInt32(buf[1]) << 16) | (UInt32(buf[2]) << 8) | UInt32(buf[3])
    }

    public static func latestMtime(forDB dbURL: URL) -> TimeInterval {
        let dbT = statMeta(path: dbURL.path).map { Double($0.sec) + Double($0.nsec) / 1_000_000_000.0 } ?? 0
        let walT = statMeta(path: dbURL.path + "-wal").map { Double($0.sec) + Double($0.nsec) / 1_000_000_000.0 } ?? 0
        return max(dbT, walT)
    }

    public static func fileFingerprint(forDB dbURL: URL) -> String {
        let d = statMeta(path: dbURL.path)
        let w = statMeta(path: dbURL.path + "-wal")
        let chg = d != nil ? sqliteChangeCounter(path: dbURL.path) : 0
        return "\(d?.sec ?? 0).\(d?.nsec ?? 0):\(d?.size ?? 0):\(chg):\(w?.sec ?? 0).\(w?.nsec ?? 0):\(w?.size ?? 0)"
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

        guard !cwd.isEmpty else { return nil }
        return changed.prefix(6).first { dbWorkspaceMatch($0.url, cwd: cwd) == .matches }?.id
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
        let cleanCwd: String = {
            let trimmed = cwd.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.count > 1 && trimmed.hasSuffix("/") {
                return String(trimmed.dropLast())
            }
            return trimmed
        }()
        guard !cleanCwd.isEmpty, statMeta(path: dbURL.path) != nil else { return .unknown }
        // A locked database is unknown, not permission to read an immutable (possibly stale) view.
        return queryWorkspaceMatch(dbURL, cleanCwd: cleanCwd) ?? .unknown
    }

    private static func blobMatchesWorkspacePath(_ blob: Data, cleanCwd: String) -> Bool {
        func matches(_ payload: Data, depth: Int) -> Bool {
            // Some older databases store a bare path/URI instead of a protobuf message.
            if let text = String(data: payload, encoding: .utf8),
               text.rangeOfCharacter(from: .controlCharacters) == nil {
                let path: String
                if text.hasPrefix("file://"), let url = URL(string: text), url.isFileURL {
                    path = url.path
                } else {
                    path = text
                }
                if path == cleanCwd || path.hasPrefix(cleanCwd == "/" ? "/" : cleanCwd + "/") { return true }
            }
            guard depth < 6 else { return false }
            for field in AntigravityCLIStatsReader.parseProtobufFields(payload) where field.wireType == 2 {
                if matches(field.bytes, depth: depth + 1) { return true }
            }
            return false
        }
        return matches(blob, depth: 0)
    }

    private static func queryWorkspaceMatch(_ dbURL: URL, cleanCwd: String) -> WorkspaceMatch? {
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let handle = db else {
            if let db { sqlite3_close(db) }
            return nil
        }
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle, 100)

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT data FROM trajectory_metadata_blob LIMIT 2", -1, &stmt, nil) == SQLITE_OK,
              let s = stmt else {
            let err = sqlite3_errmsg(handle).map { String(cString: $0).lowercased() } ?? ""
            return err.contains("no such table") ? .unknown : nil
        }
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

        var stepRC: Int32 = SQLITE_OK
        while true {
            stepRC = sqlite3_step(s)
            if stepRC != SQLITE_ROW { break }
            if let ptr = sqlite3_column_blob(s, 0) {
                let len = Int(sqlite3_column_bytes(s, 0))
                if len > 0 {
                    let blob = Data(bytes: ptr, count: len)
                    if blobMatchesWorkspacePath(blob, cleanCwd: cleanCwd) {
                        return .matches
                    }
                    if pathMarkers.contains(where: { blob.range(of: $0) != nil }) {
                        sawWorkspaceMetadata = true
                    }
                }
            }
        }
        guard stepRC == SQLITE_DONE else { return nil }
        return sawWorkspaceMetadata ? .mismatches : .unknown
    }

    public enum LatestGenResult: Sendable {
        case row(CLILatestGenRow)
        case empty
        case busy
    }

    public static func latestGenRow(in dbURL: URL) -> CLILatestGenRow? {
        guard case .row(let row) = latestGenResult(in: dbURL) else { return nil }
        return row
    }

    /// A failed read is not an empty baseline. Never bypass a SQLite lock with an immutable read.
    public static func latestGenResult(in dbURL: URL) -> LatestGenResult {
        var st = stat()
        guard lstat(dbURL.path, &st) == 0 else { return errno == ENOENT ? .empty : .busy }
        guard st.st_mode & S_IFMT == S_IFREG else { return .busy }
        return queryLatestGenRow(dbURL)
    }

    /// Scans recently modified conversation DBs (e.g. subagent trajectories created/updated during an active turn)
    /// for a freshly written `gen_metadata` quota/verification error row to corroborate PTY output.
    public static func findRecentQuotaErrorInAnyDB(
        in conversationsDir: URL = defaultConversationsDirectory,
        baselineMtimes: [String: TimeInterval],
        modifiedAfter: TimeInterval,
        excludingConversationId: String? = nil
    ) -> (conversationId: String, trigger: CLIAutoRotateTrigger, model: String?)? {
        let current = snapshotMtimes(in: conversationsDir)
        var candidates: [(id: String, mtime: TimeInterval)] = []
        for (id, mtime) in current {
            if let excl = excludingConversationId, id.caseInsensitiveCompare(excl) == .orderedSame {
                continue
            }
            let prev = baselineMtimes[id] ?? 0
            if mtime > prev + 0.001 && mtime >= modifiedAfter - 1.0 {
                candidates.append((id, mtime))
            }
        }
        candidates.sort { $0.mtime > $1.mtime }
        for item in candidates.prefix(6) {
            let url = conversationsDir.appendingPathComponent("\(item.id).db")
            if let row = latestGenRow(in: url),
               let errStr = row.error,
               let trig = CLIQuotaErrorClassifier.classifyGenMetadataError(errStr) {
                return (item.id, trig, row.model)
            }
        }
        return nil
    }

    private static func queryLatestGenRow(_ dbURL: URL) -> LatestGenResult {
        var db: OpaquePointer?
        guard sqlite3_open_v2(dbURL.path, &db, SQLITE_OPEN_READONLY | SQLITE_OPEN_NOMUTEX, nil) == SQLITE_OK,
              let handle = db else {
            if let db { sqlite3_close(db) }
            return .busy
        }
        defer { sqlite3_close(handle) }
        sqlite3_busy_timeout(handle, 100)

        var stmt: OpaquePointer?
        guard sqlite3_prepare_v2(handle, "SELECT idx, data FROM gen_metadata ORDER BY idx DESC LIMIT 1", -1, &stmt, nil) == SQLITE_OK,
              let s = stmt else {
            let message = sqlite3_errmsg(handle).map { String(cString: $0).lowercased() } ?? ""
            return message.contains("no such table") ? .empty : .busy
        }
        defer { sqlite3_finalize(s) }

        let rc = sqlite3_step(s)
        guard rc == SQLITE_ROW else { return rc == SQLITE_DONE ? .empty : .busy }
        let idx = Int(sqlite3_column_int64(s, 0))
        let len = Int(sqlite3_column_bytes(s, 1))
        guard len > 0, let ptr = sqlite3_column_blob(s, 1) else {
            return .row(CLILatestGenRow(rowIdx: idx, model: nil, effort: nil, error: nil))
        }
        let blob = Data(bytes: ptr, count: len)
        let extracted = AntigravityCLIStatsReader.extractGenRowInfo(from: blob)
        var rowTs: Int64? = nil
        if !extracted.stepIndices.isEmpty {
            var stepStmt: OpaquePointer?
            if sqlite3_prepare_v2(handle, "SELECT metadata FROM steps WHERE idx = ? LIMIT 1", -1, &stepStmt, nil) == SQLITE_OK,
               let st = stepStmt {
                defer { sqlite3_finalize(st) }
                for si in extracted.stepIndices {
                    sqlite3_reset(st)
                    sqlite3_bind_int64(st, 1, Int64(si))
                    if sqlite3_step(st) == SQLITE_ROW, let sptr = sqlite3_column_blob(st, 0) {
                        let slen = Int(sqlite3_column_bytes(st, 0))
                        if slen > 0 {
                            let sdata = Data(bytes: sptr, count: slen)
                            if let ts = AntigravityCLIStatsReader.parseStepMetadata(sdata).timestamp {
                                rowTs = ts
                                break
                            }
                        }
                    }
                }
            }
        }
        return .row(CLILatestGenRow(
            rowIdx: idx,
            model: extracted.baseModel,
            effort: extracted.effort,
            error: extracted.error,
            timestamp: rowTs
        ))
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

// MARK: - Terminal Input Classifier (Filters Focus/Mouse/DA Replies)

public struct CLIInputClassifier {
    private var pending: [UInt8] = []
    private var paste = false
    private var escapeAt: DispatchTime?

    public init() {}

    public mutating func expireEscape(now: DispatchTime = .now()) -> Bool {
        guard let escapeAt, now >= escapeAt + .milliseconds(80) else { return false }
        self.escapeAt = nil
        pending.removeAll()
        return !paste
    }

    public struct Classification: Equatable, Sendable {
        public let hasRealKeystroke: Bool
        public let hasEnterKey: Bool

        public init(hasRealKeystroke: Bool, hasEnterKey: Bool) {
            self.hasRealKeystroke = hasRealKeystroke
            self.hasEnterKey = hasEnterKey
        }
    }

    /// Distinguishes genuine user keyboard input from automatic terminal replies on STDIN
    /// (focus in/out `ESC [ I` / `ESC [ O`, SGR/X10 mouse tracking `ESC [ < ... M/m` / `ESC [ M ...`,
    /// device attribute `ESC [ ? ... c`, cursor position `ESC [ ... R`, and OSC color replies `ESC ] ...`).
    public static func classify(_ bytes: ArraySlice<UInt8>) -> Classification {
        var parser = CLIInputClassifier()
        let result = parser.consume(bytes)
        return Classification(hasRealKeystroke: result.hasRealKeystroke || (parser.pending == [27] && !parser.paste),
                              hasEnterKey: result.hasEnterKey)
    }

    public mutating func consume(_ bytes: ArraySlice<UInt8>, now: DispatchTime = .now()) -> Classification {
        var hasReal = expireEscape(now: now)
        let arr = pending + bytes
        pending.removeAll(keepingCapacity: true)
        escapeAt = nil
        var i = 0
        var hasEnter = false

        while i < arr.count {
            let b = arr[i]
            if paste {
                let end: [UInt8] = [27, 91, 50, 48, 49, 126]
                if b == 27 && end.starts(with: arr[i...].prefix(end.count)) {
                    guard arr.count - i >= end.count else { break }
                    i += end.count
                    paste = false
                } else { i += 1 }
                continue
            }
            if b == 0x1B { // ESC
                guard i + 1 < arr.count else { escapeAt = now; break }
                let next = arr[i + 1]
                if next == 0x5B { // CSI: ESC [
                    var j = i + 2
                    // Legacy X10 mouse event: ESC [ M <cb> <cx> <cy>
                    if j < arr.count && arr[j] == 0x4D {
                        guard j + 4 <= arr.count else { break }
                        i = j + 4
                        continue
                    }
                    while j < arr.count && !(arr[j] >= 0x40 && arr[j] <= 0x7E) {
                        j += 1
                    }
                    if j < arr.count {
                        let finalByte = arr[j]
                        let params = arr[(i + 2)..<j]
                        let isFocus = (params.isEmpty && (finalByte == 0x49 || finalByte == 0x4F)) // I / O
                        let isSGRMouse = (params.first == 0x3C && (finalByte == 0x4D || finalByte == 0x6D)) // <...M/m
                        let isDeviceAttr = (finalByte == 0x63 && (params.first == 0x3F || params.first == 0x3E || params.first == 0x3D)) // ?/>/=...c
                        let isCursorPosReport = (finalByte == 0x52 && params.contains(0x3B)) // row;colR
                        let isDECRPM = (finalByte == 0x79 && params.first == 0x3F) // ?...$y
                        let isKittyQueryReply = (finalByte == 0x75 && params.first == 0x3F) // ?...u
                        let isDSR = (finalByte == 0x6E && (params.first == 0x3F || params.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x3B })) // ?...n / 0n
                        let isWindowReport = (finalByte == 0x74 && !params.isEmpty && params.allSatisfy { ($0 >= 0x30 && $0 <= 0x39) || $0 == 0x3B }) // 4;...t / 8;...t
                        let isBracketedPasteMarker = (finalByte == 0x7E && (params == [0x32, 0x30, 0x30] || params == [0x32, 0x30, 0x31]))
                        if isBracketedPasteMarker { paste = params.last == 0x30 }
                        if !isFocus && !isSGRMouse && !isDeviceAttr && !isCursorPosReport
                            && !isDECRPM && !isKittyQueryReply && !isDSR && !isWindowReport && !isBracketedPasteMarker {
                            hasReal = true
                            // Recognize Kitty keyboard protocol Enter (`ESC [ 13 u`, `ESC [ 13;1 u`, `ESC [ 13;1:1 u`)
                            if finalByte == 0x75, let pStr = String(bytes: params, encoding: .ascii) {
                                if pStr == "13" || pStr == "13;1" || pStr == "13;1:1" || pStr == "13:13" || pStr == "13:13;1" {
                                    hasEnter = true
                                }
                            }
                        }
                        i = j + 1
                        continue
                    }
                    // Truncated CSI sequence
                    break
                } else if next == 0x5D || next == 0x50 || next == 0x5F { // OSC, DCS, APC
                    var j = i + 2
                    while j < arr.count {
                        if next == 0x5D && arr[j] == 7 { break }
                        if arr[j] == 0x5C && arr[j - 1] == 27 { break }
                        j += 1
                    }
                    guard j < arr.count else { break }
                    i = j + 1
                    continue
                } else {
                    // Alt+<key> or SS3 arrow/function key (`ESC O A..D`)
                    hasReal = true
                    i += 2
                    continue
                }
            }

            if b == 0x0D || b == 0x0A {
                hasReal = true
                hasEnter = true
            } else if b >= 0x20 || b == 0x09 || b == 0x7F || (b >= 0x01 && b <= 0x1A) {
                hasReal = true
            }
            i += 1
        }
        if i < arr.count, arr.count - i <= 4096 { pending = Array(arr[i...]) }
        return Classification(hasRealKeystroke: hasReal, hasEnterKey: hasEnter)
    }
}

// MARK: - Per-Process agy --log-file Monitor

public struct CLILogSignals: Equatable, Sendable {
    public var conversationId: String? = nil
    public var authenticatedEmail: String? = nil
    public var model: String? = nil
    public var effort: String? = nil
    public var cycleMode: String? = nil
    public var didSendUserMessage: Bool = false
    public var didCancelOrRewind: Bool = false
    public var didRedraw: Bool = false
    public var resumedActiveCascade: Bool = false

    public init(
        conversationId: String? = nil,
        authenticatedEmail: String? = nil,
        model: String? = nil,
        effort: String? = nil,
        cycleMode: String? = nil,
        didSendUserMessage: Bool = false,
        didCancelOrRewind: Bool = false,
        didRedraw: Bool = false,
        resumedActiveCascade: Bool = false
    ) {
        self.conversationId = conversationId
        self.authenticatedEmail = authenticatedEmail
        self.model = model
        self.effort = effort
        self.cycleMode = cycleMode
        self.didSendUserMessage = didSendUserMessage
        self.didCancelOrRewind = didCancelOrRewind
        self.didRedraw = didRedraw
        self.resumedActiveCascade = resumedActiveCascade
    }
}

public enum CLILogMonitor {
    private static let validCycleModes: Set<String> = ["auto", "plan", "accept-edits"]

    /// Parses lines emitted by `agy --log-file` into isolated per-process session signals.
    /// Captures root conversation IDs (`Streaming/Resuming/Created conversation <uuid>`), OAuth email,
    /// live `/model` overrides, `Shift+Tab` cycle-mode transitions, user turn start, cancel/rewind,
    /// and full TUI redraws (`RerenderAll`) without cross-talk from subagents or other terminals.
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

            // 2. Accept standalone and glog-prefixed OAuth events, not quoted prompt text.
            if let r = line.range(of: "authenticated successfully as ") {
                let prefix = line[..<r.lowerBound].trimmingCharacters(in: .whitespaces)
                guard prefix.isEmpty || prefix == "OAuth:" || prefix.hasSuffix("] OAuth:") || prefix.hasSuffix("]") else { continue }
                let rest = line[r.upperBound...]
                if let token = rest.split(whereSeparator: \.isWhitespace).first {
                    let email = String(token).trimmingCharacters(in: CharacterSet(charactersIn: ".,;:)\"'"))
                    if email.contains("@") && !email.contains(" ") {
                        // Conflicting accounts in one read must fail the handshake, not last-write-win.
                        if let prior = out.authenticatedEmail, prior.caseInsensitiveCompare(email) != .orderedSame {
                            out.authenticatedEmail = ""
                        } else { out.authenticatedEmail = email }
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

            // 5. Active turn lifecycle, cancel/rewind, and full TUI redraws
            if line.contains("Forwarding user message to conversation ")
                || line.contains("Sending user message to conversation ")
                || line.contains("SEND_USER_CASCADE_MESSAGE_LATENCY") {
                out.didSendUserMessage = true
                out.didCancelOrRewind = false
            }
            if line.contains("Cancelling in-progress response")
                || line.contains("CancelCascadeInvocation requested")
                || line.contains("Rewinding conversation ")
                || line.contains("Reverted conversation ") {
                out.didCancelOrRewind = true
                out.didSendUserMessage = false
                out.resumedActiveCascade = false
            }
            if line.contains("(RerenderAll)") {
                out.didRedraw = true
            }
            if line.contains("GetConversationDetail: found conversation ") && line.contains("(active=true)") {
                out.resumedActiveCascade = true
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

/// Only this fresh, exclusive file is ever authoritative. A requested log is an append-only
/// mirror, copied on exit outside the credential lock; it is never read for session events.
public struct CLIPrivateLog {
    public let url: URL
    public let arguments: [String]
    private let mirror: String?

    public init(arguments args: [String], prefix: String) throws {
        let path = FileManager.default.temporaryDirectory.appendingPathComponent("\(prefix)-\(getpid())-\(UUID().uuidString).log")
        var result = ["--log-file", path.path]
        var i = 0
        while i < args.count, args[i] != "--" {
            let arg = args[i]
            if arg == "--log-file" {
                guard i + 1 < args.count else { throw POSIXError(.EINVAL) }
                i += 2
            } else if arg.hasPrefix("--log-file=") {
                i += 1
            } else {
                result.append(arg); i += 1
                if CLIWrapperArgBuilder.valuedFlags.contains(arg), i < args.count {
                    result.append(args[i]); i += 1
                }
            }
        }
        result.append(contentsOf: args[i...])
        let fd = open(path.path, O_WRONLY | O_CLOEXEC | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600)
        guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        close(fd)
        url = path
        arguments = result
        mirror = CLIWrapperArgBuilder.extractLogFilePath(from: args)
    }

    public func finish() {
        defer { unlink(url.path) }
        guard let mirror else { return }
        do {
            let src = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
            guard src >= 0 else { throw POSIXError(.EIO) }
            let input = FileHandle(fileDescriptor: src, closeOnDealloc: true)
            var st = stat()
            guard fstat(src, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { throw POSIXError(.EINVAL) }
            let dst = open(mirror, O_WRONLY | O_APPEND | O_CREAT | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW, 0o600)
            guard dst >= 0 else { throw POSIXError(.EIO) }
            let output = FileHandle(fileDescriptor: dst, closeOnDealloc: true)
            var dest = stat()
            guard fstat(dst, &dest) == 0, dest.st_mode & S_IFMT == S_IFREG,
                  dest.st_dev != st.st_dev || dest.st_ino != st.st_ino else { throw POSIXError(.EINVAL) }
            var remaining = Int(st.st_size)
            while remaining > 0, let chunk = try input.read(upToCount: min(remaining, 65536)), !chunk.isEmpty {
                try output.write(contentsOf: chunk)
                remaining -= chunk.count
            }
        } catch { fputs("Open AGManager: could not mirror --log-file\n", stderr) }
    }
}

/// Incremental read-only tailer for a single `agy --log-file` path.
public final class CLILogFileTailer {
    public let url: URL
    private var offset: UInt64 = 0
    private var identity: (device: dev_t, inode: ino_t)?
    private var remainder = Data()

    public init(url: URL, startAtEnd: Bool = false) {
        self.url = url
        var st = stat()
        if startAtEnd, stat(url.path, &st) == 0 {
            identity = (st.st_dev, st.st_ino)
            offset = UInt64(max(0, st.st_size))
        }
    }

    public func poll() -> CLILogSignals? {
        let fd = open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var st = stat()
        guard fstat(fd, &st) == 0, st.st_mode & S_IFMT == S_IFREG else { return nil }
        let fh = FileHandle(fileDescriptor: fd, closeOnDealloc: false)
        let fileSize = UInt64(max(0, st.st_size))
        let rotated = identity.map { $0.device != st.st_dev || $0.inode != st.st_ino } ?? false
        identity = (st.st_dev, st.st_ino)
        if rotated || fileSize < offset {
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
        let escaped = helperPath.replacingOccurrences(of: "'", with: "'\\''")
        return """
        \(markerStart)
        agy() {
          if [ -x '\(escaped)' ] && [ "${OPENAG_RAW:-0}" != "1" ]; then
            '\(escaped)' "$@"
          else
            command agy "$@"
          fi
        }
        \(markerEnd)
        """
    }

    public static func isShellIntegrationInstalled(rcFile: URL = defaultRCFile) -> Bool {
        guard let rc = try? readRCFile(rcFile) else { return false }
        return (try? markerRange(in: rc.text)) != nil
    }

    public static func install(
        helperPath: String = defaultHelperPath,
        rcFile: URL = defaultRCFile,
        localBinDir: URL = defaultLocalBinDirectory
    ) throws {
        guard !helperPath.isEmpty, !helperPath.contains("\0"), !helperPath.contains(where: \.isNewline) else {
            throw POSIXError(.EINVAL)
        }
        let rc = try readRCFile(rcFile)
        var updated = rc.text
        let block = shellSnippet(helperPath: helperPath) + "\n"
        if let range = try markerRange(in: updated) {
            updated.replaceSubrange(range, with: block)
        } else {
            if !updated.isEmpty && !updated.hasSuffix("\n") { updated.append("\n") }
            updated.append(block)
        }

        let fm = FileManager.default
        try fm.createDirectory(at: localBinDir, withIntermediateDirectories: true)
        let link = localBinDir.appendingPathComponent("agy-auto").path
        if let info = try linkInfo(link) {
            guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFLNK) else { throw POSIXError(.EEXIST) }
            let destination = try fm.destinationOfSymbolicLink(atPath: link)
            if destination != helperPath {
                guard ownsLink(destination, rc: rc.text) else { throw POSIXError(.EEXIST) }
                let temp = localBinDir.appendingPathComponent(".agy-auto.\(UUID().uuidString)").path
                try fm.createSymbolicLink(atPath: temp, withDestinationPath: helperPath)
                guard rename(temp, link) == 0 else {
                    let error = POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
                    unlink(temp)
                    throw error
                }
            }
        } else {
            try fm.createSymbolicLink(atPath: link, withDestinationPath: helperPath)
        }
        if updated != rc.text {
            try SystemOps.atomicReplace(path: rcFile.path, data: Data(updated.utf8), mode: rc.mode, followSymlinks: true)
        }
    }

    public static func uninstall(
        rcFile: URL = defaultRCFile,
        localBinDir: URL = defaultLocalBinDirectory
    ) throws {
        let rc = try readRCFile(rcFile)
        let link = localBinDir.appendingPathComponent("agy-auto").path
        if let info = try linkInfo(link) {
            guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFLNK),
                  ownsLink(try FileManager.default.destinationOfSymbolicLink(atPath: link), rc: rc.text) else {
                throw POSIXError(.EEXIST)
            }
            guard unlink(link) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        if let range = try markerRange(in: rc.text) {
            var cleaned = rc.text
            cleaned.removeSubrange(range)
            try SystemOps.atomicReplace(path: rcFile.path, data: Data(cleaned.utf8), mode: rc.mode, followSymlinks: true)
        }
    }

    private static func ownsLink(_ destination: String, rc: String) -> Bool {
        destination == defaultHelperPath || rc.contains(shellSnippet(helperPath: destination))
    }

    private static func linkInfo(_ path: String) throws -> stat? {
        var info = stat()
        if lstat(path, &info) == 0 { return info }
        if errno == ENOENT { return nil }
        throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
    }

    private static func readRCFile(_ url: URL) throws -> (text: String, mode: mode_t) {
        // Only a genuinely absent file may be initialized. A broken symlink, a failed
        // read or invalid UTF-8 must not turn a user's shell configuration into a blank one.
        guard try linkInfo(url.path) != nil else { return ("", 0o600) }
        var info = stat()
        guard stat(url.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw POSIXError(.EINVAL) }
        let text = try String(contentsOf: url, encoding: .utf8)
        guard !text.contains("\0") else { throw POSIXError(.EINVAL) }
        return (text, info.st_mode & 0o777)
    }

    // Only whole marker lines belong to us; never merge adjacent user commands or
    // guess which text to delete when a block is incomplete or duplicated.
    private static func markerRange(in text: String) throws -> Range<String.Index>? {
        var start: String.Index?
        var end: String.Index?
        var cursor = text.startIndex
        while cursor < text.endIndex {
            let line = text.lineRange(for: cursor..<cursor)
            let content = text[line].trimmingCharacters(in: .newlines)
            if content == markerStart {
                guard start == nil else { throw POSIXError(.EINVAL) }
                start = cursor
            } else if content == markerEnd {
                guard start != nil, end == nil else { throw POSIXError(.EINVAL) }
                end = line.upperBound
            }
            cursor = line.upperBound
        }
        guard let start else { return nil }
        guard let end else { throw POSIXError(.EINVAL) }
        return start..<end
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
