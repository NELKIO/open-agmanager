import CryptoKit
import Foundation
import SwiftUI
import OpenAGCore

@MainActor
final class PatcherEngine: ObservableObject {
    @Published var states: [TargetKind: TargetState] = {
        var dict: [TargetKind: TargetState] = [:]
        for kind in TargetKind.allCases {
            dict[kind] = TargetState(kind: kind)
        }
        return dict
    }()

    @Published var logs: [LogEntry] = []
    @Published var isBusy: Bool = false
    @Published var isScanning: Bool = false

    private let defaultsPrefix = "customPath."
    private let autoScanEnabled: Bool
    private var scanGeneration: [TargetKind: Int] = [:]

    private struct OpMessages: Sendable {
        var successes: [String] = []
        var warnings: [String] = []
    }

    init(autoScan: Bool = true) {
        self.autoScanEnabled = autoScan
        log(.info, "Open AGManager v2.2 (Native Swift) ready.")
        if autoScan {
            Task { await rescanAll() }
        }
    }

    func customPath(for kind: TargetKind) -> String? {
        guard autoScanEnabled else { return nil }
        return UserDefaults.standard.string(forKey: defaultsPrefix + kind.rawValue)
    }

    func setCustomPath(_ path: String?, for kind: TargetKind) {
        if let path, !path.isEmpty {
            UserDefaults.standard.set(path, forKey: defaultsPrefix + kind.rawValue)
            log(.info, "Custom path for \(kind.title): \(path)")
        } else {
            UserDefaults.standard.removeObject(forKey: defaultsPrefix + kind.rawValue)
            log(.info, "Cleared custom path for \(kind.title)")
        }
        Task { await rescan(kind: kind) }
    }

    func log(_ level: LogLevel, _ message: String) {
        logs.append(LogEntry(timestamp: Date(), level: level, message: message))
        if logs.count > 400 {
            logs.removeFirst(logs.count - 400)
        }
    }

    func clearLogs() {
        logs.removeAll()
    }

    // MARK: - Probing

    func rescanAll() async {
        guard !isScanning && !isBusy else { return }
        isScanning = true
        defer { isScanning = false }

        var expectedGen: [TargetKind: Int] = [:]
        for kind in TargetKind.allCases {
            states[kind]?.status = .scanning
            let next = (scanGeneration[kind] ?? 0) + 1
            scanGeneration[kind] = next
            expectedGen[kind] = next
        }

        let customSnapshot: [TargetKind: String?] = Dictionary(
            uniqueKeysWithValues: TargetKind.allCases.map { ($0, customPath(for: $0)) }
        )

        let results: [TargetState] = await withTaskGroup(of: TargetState.self) { group in
            for kind in TargetKind.allCases {
                let custom = customSnapshot[kind] ?? nil
                group.addTask {
                    Self.probeSync(kind: kind, customPath: custom)
                }
            }
            var collected: [TargetState] = []
            for await state in group {
                collected.append(state)
            }
            return collected
        }

        for state in results {
            if scanGeneration[state.kind] == expectedGen[state.kind] {
                states[state.kind] = state
            }
        }
    }

    func rescan(kind: TargetKind) async {
        let next = (scanGeneration[kind] ?? 0) + 1
        scanGeneration[kind] = next
        states[kind]?.status = .scanning
        let custom = customPath(for: kind)
        let state = await Task.detached(priority: .userInitiated) {
            Self.probeSync(kind: kind, customPath: custom)
        }.value
        if scanGeneration[kind] == next {
            states[kind] = state
        }
    }

    nonisolated private static func probeSync(kind: TargetKind, customPath: String?) -> TargetState {
        let start = CFAbsoluteTimeGetCurrent()
        var state = TargetState(kind: kind)

        guard let path = SystemOps.discoverPath(for: kind, customPath: customPath) else {
            state.status = .notFound
            state.scanDurationMs = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
            return state
        }

        state.path = path
        state.fileSize = SystemOps.fileSize(path)
        state.hasBackup = FileManager.default.fileExists(atPath: path + kind.backupExtension)
        state.isWriteLocked = SystemOps.isWriteLocked(path)
        state.isWritable = SystemOps.isWritable(path)

        switch kind {
        case .agy:
            guard let binary = SystemOps.validatedBinaryPath(path) else {
                state.status = .error("Not a supported Mach-O executable")
                return state
            }
            do {
                let data = try Data(contentsOf: URL(fileURLWithPath: path))
                let matches = Gates.cliGates.compactMap { $0.evaluate(in: data) }
                if matches.isEmpty {
                    state.status = .error("Signature not found (unsupported version?)")
                } else {
                    // Read Info.plist only; a probe must never launch a selected file.
                    state.version = SystemOps.ideVersion(for: binary)
                    let unpatched = matches.filter {
                        if case .unpatched = $0.kind { return true }
                        return false
                    }
                    if unpatched.isEmpty {
                        let names = matches.map(\.gateName).joined(separator: ", ")
                        state.status = .patched(details: names)
                    } else {
                        let names = unpatched.map(\.gateName).joined(separator: ", ")
                        state.status = .unpatched(details: names)
                    }
                }
            } catch {
                state.status = .error(error.localizedDescription)
            }

        case .manager:
            do {
                guard let binary = SystemOps.validatedBinaryPath(path) else { throw POSIXError(.ENOEXEC) }
                let data = try Data(contentsOf: URL(fileURLWithPath: binary))
                if let match = Gates.managerGates.lazy.compactMap({ $0.evaluate(in: data) }).first {
                    switch match.kind {
                    case .patched:
                        state.status = .patched(details: match.gateName)
                    case .unpatched:
                        state.status = .unpatched(details: match.gateName)
                    }
                } else {
                    state.status = .error("Signature not found")
                }
            } catch {
                state.status = .error(error.localizedDescription)
            }

        case .ide:
            state.version = SystemOps.ideVersion(for: path)
            do {
                let content = try String(contentsOfFile: path, encoding: .utf8)
                if content.contains(Gates.ideDone) {
                    state.status = .patched(details: "isGoogleInternal -> true")
                } else if content.range(of: Gates.idePattern, options: .regularExpression) != nil {
                    state.status = .unpatched(details: "isGoogleInternal")
                } else {
                    state.status = .error("Pattern not found")
                }
            } catch {
                state.status = .error(error.localizedDescription)
            }
        }

        state.scanDurationMs = Int((CFAbsoluteTimeGetCurrent() - start) * 1000)
        return state
    }

    // MARK: - Patch

    func patch(kind: TargetKind) async {
        guard !isBusy && !isScanning, let state = states[kind], let path = state.path else { return }
        isBusy = true
        defer { isBusy = false }

        log(.step, "Patching \(kind.title): \(path)")

        let outcome: Result<OpMessages, Error> = await Task.detached(priority: .userInitiated) {
            Self.performPatch(kind: kind, path: path)
        }.value

        switch outcome {
        case .success(let out):
            for m in out.successes { log(.success, m) }
            for w in out.warnings { log(.warning, w) }
        case .failure(let error):
            log(.error, "Patch failed: \(error.localizedDescription)")
        }

        await rescan(kind: kind)
    }

    // Use the same transaction for direct and administrator writes. Only the copy is
    // recursively signed. The original bundle is the rollback image, not just one file.
    nonisolated private static func replaceBundle(_ bundle: String, target: String, backup: String,
                                                  replacement: Data?, binary: Bool) throws {
        guard target.hasPrefix(bundle + "/Contents/"), backup.hasPrefix(target) else { throw POSIXError(.EINVAL) }
        let input = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { if replacement != nil { try? FileManager.default.removeItem(at: input) } }
        if let replacement { try SystemOps.atomicReplace(path: input.path, data: replacement, mode: 0o600) }
        let digest = replacement.map { SHA256.hash(data: $0).map { String(format: "%02x", $0) }.joined() } ?? ""
        let args = [bundle, target, backup, input.path, digest, binary ? "1" : "0"]
        let script = #"""
        set -eu
        umask 077
        LIVE=$1 TARGET=$2 BACKUP=$3 INPUT=$4 DIGEST=$5
        [ -d "$LIVE" ] && [ ! -L "$LIVE" ] || exit 1
        [ -f "$TARGET" ] && [ ! -L "$TARGET" ] && [ ! -L "$BACKUP" ] || exit 1
        WORK=$(/usr/bin/mktemp -d "${LIVE}.recovery.XXXXXXXX")
        ORIGINAL="$WORK/original.app"
        STAGE="$WORK/${LIVE##*/}"
        NEW="$STAGE${TARGET#"$LIVE"}"
        BAK="$STAGE${BACKUP#"$LIVE"}"
        COMMITTED=0
        cleanup() {
            status=$?
            trap - EXIT HUP INT TERM
            if [ "$COMMITTED" = 0 ] && [ -d "$ORIGINAL" ]; then
                if [ -e "$LIVE" ] || [ -L "$LIVE" ] || ! /bin/mv -nh "$ORIGINAL" "$LIVE" || [ -e "$ORIGINAL" ]; then
                    echo "Rollback failed: cannot restore $LIVE. Original bundle retained at $ORIGINAL; recovery directory: $WORK" >&2
                    exit 1
                fi
                echo "Replacement failed; original bundle restored to $LIVE" >&2
            fi
            /bin/rm -rf "$WORK" || echo "Recovery directory retained at $WORK" >&2
            exit "$status"
        }
        trap cleanup EXIT
        trap 'exit 1' HUP INT TERM
        /usr/bin/ditto "$LIVE" "$STAGE"
        [ "$(cd "${NEW%/*}" && pwd -P)" = "${NEW%/*}" ] || exit 1
        [ -f "$NEW" ] && [ ! -L "$NEW" ] && [ ! -L "$BAK" ] || exit 1
        if [ -n "$DIGEST" ]; then
            [ -f "$INPUT" ] && [ ! -L "$INPUT" ] || exit 1
            if [ ! -e "$BAK" ]; then /bin/cp -pP "$NEW" "$BAK"; fi
            /bin/cp -pP "$NEW" "$WORK/replacement"
            /bin/cat "$INPUT" > "$WORK/replacement"
            SUM=$(/usr/bin/shasum -a 256 < "$WORK/replacement")
            [ "${SUM%% *}" = "$DIGEST" ] || exit 1
            /bin/chmod ug-s "$WORK/replacement"
            if [ "$6" = 1 ]; then /usr/bin/codesign --force --sign - "$WORK/replacement"; fi
        else
            [ -f "$BAK" ] || exit 1
            /bin/cp -pP "$BAK" "$WORK/replacement"
        fi
        [ -f "$BAK" ] && [ ! -L "$BAK" ] || exit 1
        /bin/cp -pP "$BAK" "$WORK/backup"
        /bin/mv -fh "$WORK/replacement" "$NEW"
        /usr/bin/codesign --force --deep --sign - "$STAGE"
        /usr/bin/codesign --verify --deep --strict "$STAGE"
        /usr/bin/cmp "$BAK" "$WORK/backup"
        /bin/mv -h "$LIVE" "$ORIGINAL"
        /bin/mv -nh "$STAGE" "$LIVE"
        [ ! -e "$STAGE" ] || exit 1
        COMMITTED=1
        """#
        let direct = access((bundle as NSString).deletingLastPathComponent, W_OK) == 0 && access(target, W_OK) == 0
        let result = direct ? SystemOps.runProcess("/bin/sh", arguments: ["-c", script, "_"] + args, timeout: 240)
                            : SystemOps.runPrivilegedScript(script, args: args, timeout: 240)
        guard result.exitCode == 0 else {
            throw NSError(domain: "OpenAGManager", code: Int(result.exitCode), userInfo: [
                NSLocalizedDescriptionKey: "Bundle transaction failed (\(result.exitCode)): \(result.stderr)"
            ])
        }
    }

    // Standalone targets have only one atomic rename. There is no fallible signing
    // step after replacement. Retain the backup even on an interrupted rename.
    nonisolated private static let prepareReplacement = """
    WORK=$(/usr/bin/mktemp -d "${TARGET}.agtmp.XXXXXXXX")
    trap '/bin/rm -rf "$WORK"' EXIT
    TMP="$WORK/new"
    /bin/cp -pP "$TARGET" "$WORK/original"
    [ ! -L "$WORK/original" ] || exit 1
    """

    nonisolated private static let commitReplacement = """
    [ ! -L "$TARGET" ] && [ -f "$TARGET" ] || exit 1
    /bin/mv -fh "$TMP" "$TARGET"
    """

    nonisolated private static func performPatch(kind: TargetKind, path: String) -> Result<OpMessages, Error> {
        var out = OpMessages()

        // 1. Validate & compute patched bytes in memory BEFORE modifying disk or creating backups
        let patchedData: Data
        let hashBefore: String
        switch kind {
        case .agy:
            do {
                var data = try Data(contentsOf: URL(fileURLWithPath: path))
                hashBefore = SystemOps.sha256Short(data)
                let matches = Gates.cliGates.compactMap { $0.evaluate(in: data) }
                if matches.isEmpty {
                    return .failure(NSError(domain: "OpenAGManager", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: "No matching gate signature found in agy binary"
                    ]))
                }
                var applied = 0
                for m in matches {
                    if case .unpatched(let offsets) = m.kind {
                        for off in offsets {
                            data.replaceSubrange(off..<(off + m.fixBytes.count), with: m.fixBytes)
                            out.successes.append("Applied \(m.gateName) @ 0x\(String(off, radix: 16))")
                            applied += 1
                        }
                    }
                }
                if applied == 0 {
                    out.successes.append("Already patched — no byte changes needed")
                    return .success(out)
                }
                patchedData = data
            } catch {
                return .failure(error)
            }

        case .manager:
            do {
                var data = try Data(contentsOf: URL(fileURLWithPath: path))
                hashBefore = SystemOps.sha256Short(data)
                guard let match = Gates.managerGates.lazy.compactMap({ $0.evaluate(in: data) }).first else {
                    return .failure(NSError(domain: "OpenAGManager", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: "No matching gate signature found in manager binary"
                    ]))
                }
                switch match.kind {
                case .patched:
                    out.successes.append("Already patched (\(match.gateName))")
                    return .success(out)
                case .unpatched(let offsets):
                    for off in offsets {
                        data.replaceSubrange(off..<(off + match.fixBytes.count), with: match.fixBytes)
                        out.successes.append("Applied \(match.gateName) @ 0x\(String(off, radix: 16))")
                    }
                }
                patchedData = data
            } catch {
                return .failure(error)
            }

        case .ide:
            do {
                let content = try String(contentsOfFile: path, encoding: .utf8)
                hashBefore = SystemOps.sha256Short(Data(content.utf8))
                if content.contains(Gates.ideDone) {
                    out.successes.append("Already patched")
                    return .success(out)
                }
                let regex = try NSRegularExpression(pattern: Gates.idePattern)
                let range = NSRange(content.startIndex..., in: content)
                let count = regex.numberOfMatches(in: content, range: range)
                guard count > 0 else {
                    return .failure(NSError(domain: "OpenAGManager", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: "isGoogleInternal pattern not found in main.js"
                    ]))
                }
                let patched = regex.stringByReplacingMatches(in: content, range: range, withTemplate: "$1true")
                patchedData = Data(patched.utf8)
                out.successes.append("Patched \(count) occurrence(s) in main.js")
            } catch {
                return .failure(error)
            }
        }

        // 2. Unlock uchg if needed
        let wasLocked = SystemOps.isWriteLocked(path)
        var didRelock = false
        if wasLocked {
            if case .failure(let err) = SystemOps.setWriteLock(path, locked: false) {
                return .failure(err)
            }
            out.successes.append("Temporarily unlocked uchg for patching")
        }
        defer {
            if wasLocked && !didRelock {
                _ = SystemOps.setWriteLock(path, locked: true)
            }
        }

        let resolvedPath = SystemOps.canonicalPath(path)
        let parentDir = (resolvedPath as NSString).deletingLastPathComponent
        let backupPath = resolvedPath + kind.backupExtension
        let fm = FileManager.default
        let canWriteDirectly = access(parentDir, W_OK) == 0 && access(resolvedPath, W_OK) == 0

        let bundle = kind == .agy ? nil : SystemOps.findAppBundle(containing: resolvedPath)
        if let bundle {
            do {
                try replaceBundle(bundle, target: resolvedPath, backup: backupPath, replacement: patchedData, binary: kind == .manager)
                if kind == .ide { SystemOps.clearIDECaches() }
                out.successes.append("Verified and installed staged bundle. Backup: \(backupPath)")
            } catch { return .failure(error) }
        } else if canWriteDirectly {
            if (try? fm.destinationOfSymbolicLink(atPath: backupPath)) != nil { return .failure(POSIXError(.ELOOP)) }
            if !fm.fileExists(atPath: backupPath) {
                do {
                    try fm.copyItem(atPath: resolvedPath, toPath: backupPath)
                    out.successes.append("Backup created: \((backupPath as NSString).lastPathComponent)")
                } catch {
                    return .failure(error)
                }
            }

            do {
                switch kind {
                case .agy, .manager:
                    try SystemOps.atomicReplaceAndSign(path: resolvedPath, data: patchedData)
                    let hashAfter = (try? Data(contentsOf: URL(fileURLWithPath: resolvedPath))).map(SystemOps.sha256Short) ?? "?"
                    out.successes.append("Ad-hoc signed · \(hashBefore) -> \(hashAfter)")
                case .ide:
                    try SystemOps.atomicReplace(path: resolvedPath, data: patchedData)
                    SystemOps.clearIDECaches()
                }
            } catch {
                return .failure(error)
            }
        } else {
            // Privileged fallback for root-owned targets (e.g., /Applications or /usr/local/bin)
            let stagingURL = fm.temporaryDirectory.appendingPathComponent("openag-patch-\(UUID().uuidString)")
            defer { try? fm.removeItem(at: stagingURL) }
            do {
                try SystemOps.atomicReplace(path: stagingURL.path, data: patchedData, mode: 0o600)
            } catch {
                return .failure(error)
            }

            let isBinaryFlag = (kind == .agy || kind == .manager) ? "1" : "0"
            let script = """
            set -e
            TARGET="$1"
            BACKUP="$2"
            STAGED="$3"
            IS_BIN="$4"
            umask 077
            [ -f "$TARGET" ] && [ ! -L "$TARGET" ] || exit 1
            [ -f "$STAGED" ] && [ ! -L "$STAGED" ] || exit 1
            [ ! -L "$BACKUP" ] || exit 1
            \(prepareReplacement)
            if [ ! -e "$BACKUP" ]; then
                /bin/cp -pP "$WORK/original" "$WORK/backup"
                /bin/mv -nh "$WORK/backup" "$BACKUP"
                [ ! -e "$WORK/backup" ] || exit 1
            fi
            /bin/cp -pP "$WORK/original" "$TMP"
            /bin/cat "$STAGED" > "$TMP"
            SUM=$(/usr/bin/shasum -a 256 < "$TMP")
            [ "${SUM%% *}" = "$5" ] || exit 1
            /bin/chmod ug-s "$TMP"
            if [ "$IS_BIN" = "1" ]; then
                /usr/bin/codesign --force --sign - "$TMP"
            fi
            \(commitReplacement)
            """
            let res = SystemOps.runPrivilegedScript(
                script,
                args: [resolvedPath, backupPath, stagingURL.path, isBinaryFlag,
                       SHA256.hash(data: patchedData).map { String(format: "%02x", $0) }.joined()],
                timeout: 120
            )
            if res.exitCode != 0 {
                let errText = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                return .failure(NSError(domain: "OpenAGManager", code: Int(res.exitCode), userInfo: [
                    NSLocalizedDescriptionKey: "Privileged patch failed: \(errText.isEmpty ? "exit \(res.exitCode)" : errText)"
                ]))
            }
            if kind == .ide {
                SystemOps.clearIDECaches()
            } else {
                let hashAfter = (try? Data(contentsOf: URL(fileURLWithPath: resolvedPath))).map(SystemOps.sha256Short) ?? "?"
                out.successes.append("Ad-hoc signed (privileged) · \(hashBefore) -> \(hashAfter)")
            }
        }

        if wasLocked {
            didRelock = true
            switch SystemOps.setWriteLock(resolvedPath, locked: true) {
            case .success:
                out.successes.append("Re-applied write lock (uchg)")
            case .failure(let err):
                out.warnings.append("Patched successfully, but failed to re-apply write lock (uchg): \(err.localizedDescription)")
            }
        }
        return .success(out)
    }

    // MARK: - Restore

    func restore(kind: TargetKind) async {
        guard !isBusy && !isScanning, let state = states[kind], let path = state.path else { return }
        let resolvedPath = SystemOps.canonicalPath(path)
        let backupPath = resolvedPath + kind.backupExtension
        guard FileManager.default.fileExists(atPath: backupPath) else {
            log(.warning, "No backup found for \(kind.title)")
            return
        }

        isBusy = true
        defer { isBusy = false }
        log(.step, "Restoring \(kind.title) from backup…")

        let outcome: Result<OpMessages, Error> = await Task.detached(priority: .userInitiated) {
            var out = OpMessages()
            let wasLocked = SystemOps.isWriteLocked(resolvedPath)
            var didRelock = false
            if wasLocked {
                if case .failure(let err) = SystemOps.setWriteLock(resolvedPath, locked: false) {
                    return .failure(err)
                }
            }
            defer {
                if wasLocked && !didRelock {
                    _ = SystemOps.setWriteLock(resolvedPath, locked: true)
                }
            }

            let parentDir = (resolvedPath as NSString).deletingLastPathComponent
            let canWriteDirectly = access(parentDir, W_OK) == 0 && access(resolvedPath, W_OK) == 0

            let bundle = kind == .agy ? nil : SystemOps.findAppBundle(containing: resolvedPath)
            if let bundle {
                do {
                    try Self.replaceBundle(bundle, target: resolvedPath, backup: backupPath, replacement: nil, binary: kind == .manager)
                    if kind == .ide { SystemOps.clearIDECaches() }
                    out.successes.append("Restored and verified \(kind.title) from \(backupPath)")
                } catch { return .failure(error) }
            } else if canWriteDirectly {
                do {
                    if (try? FileManager.default.destinationOfSymbolicLink(atPath: backupPath)) != nil { throw POSIXError(.ELOOP) }
                    let bakData = try Data(contentsOf: URL(fileURLWithPath: backupPath))
                    try SystemOps.atomicReplace(path: resolvedPath, data: bakData)
                    if kind == .ide { SystemOps.clearIDECaches() }
                    out.successes.append("Restored \(kind.title) from \((backupPath as NSString).lastPathComponent)")
                } catch {
                    return .failure(error)
                }
            } else {
                let script = """
                set -e
                TARGET="$1"
                BACKUP="$2"
                umask 077
                [ -f "$TARGET" ] && [ ! -L "$TARGET" ] || exit 1
                [ -f "$BACKUP" ] && [ ! -L "$BACKUP" ] || exit 1
                \(Self.prepareReplacement)
                /bin/cp -pP "$BACKUP" "$TMP"
                [ ! -L "$TMP" ] || exit 1
                \(Self.commitReplacement)
                """
                let res = SystemOps.runPrivilegedScript(script, args: [resolvedPath, backupPath], timeout: 120)
                if res.exitCode != 0 {
                    let errText = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    return .failure(NSError(domain: "OpenAGManager", code: Int(res.exitCode), userInfo: [
                        NSLocalizedDescriptionKey: "Privileged restore failed: \(errText.isEmpty ? "exit \(res.exitCode)" : errText)"
                    ]))
                }
                if kind == .ide { SystemOps.clearIDECaches() }
                out.successes.append("Restored \(kind.title) from \((backupPath as NSString).lastPathComponent) (privileged)")
            }

            if wasLocked {
                didRelock = true
                switch SystemOps.setWriteLock(resolvedPath, locked: true) {
                case .success:
                    out.successes.append("Re-applied write lock (uchg)")
                case .failure(let err):
                    out.warnings.append("Restored successfully, but failed to re-apply write lock (uchg): \(err.localizedDescription)")
                }
            }
            return .success(out)
        }.value

        switch outcome {
        case .success(let out):
            for m in out.successes { log(.success, m) }
            for w in out.warnings { log(.warning, w) }
        case .failure(let err):
            log(.error, "Restore failed: \(err.localizedDescription)")
        }

        await rescan(kind: kind)
    }

    // MARK: - Write Lock

    func toggleWriteLock(kind: TargetKind) async {
        guard !isBusy && !isScanning, let state = states[kind], let path = state.path else { return }
        let targetLocked = !state.isWriteLocked
        isBusy = true
        defer { isBusy = false }

        let outcome = await Task.detached(priority: .userInitiated) {
            SystemOps.setWriteLock(path, locked: targetLocked)
        }.value

        switch outcome {
        case .success:
            if targetLocked {
                log(.success, "Write-locked (chflags uchg): \(path)")
            } else {
                log(.success, "Write-unlocked (chflags nouchg): \(path)")
            }
        case .failure(let err):
            log(.error, "Failed to change lock: \(err.localizedDescription)")
        }

        await rescan(kind: kind)
    }
}
