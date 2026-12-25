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
            state.version = SystemOps.agyVersion(path)
            do {
                let data = try Data(contentsOf: URL(fileURLWithPath: path))
                let matches = Gates.cliGates.compactMap { $0.evaluate(in: data) }
                if matches.isEmpty {
                    state.status = .error("Signature not found (unsupported version?)")
                } else {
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
                let data = try Data(contentsOf: URL(fileURLWithPath: path))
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

    // Keep rollback bytes outside the bundle. Only the final replacement and any
    // intentional backup may be present when codesign seals the resources.
    nonisolated private static let prepareReplacement = """
    ROLLBACK_DIR=$(/usr/bin/mktemp -d /tmp/openag-rollback.XXXXXXXX)
    WORK=""
    CREATED_BACKUP=0
    cleanup() {
        if [ "$CREATED_BACKUP" = 1 ]; then /bin/rm -f "$BACKUP"; fi
        if [ -n "$WORK" ]; then /bin/rm -rf "$WORK"; fi
        /bin/rm -rf "$ROLLBACK_DIR"
    }
    trap cleanup EXIT
    WORK=$(/usr/bin/mktemp -d "${TARGET}.agtmp.XXXXXXXX")
    TMP="$WORK/new"
    /bin/cp -pP "$TARGET" "$ROLLBACK_DIR/original"
    [ ! -L "$ROLLBACK_DIR/original" ] || exit 1
    """

    nonisolated private static let commitReplacement = """
    [ ! -L "$TARGET" ] && [ -f "$TARGET" ] || exit 1
    /bin/mv -fh "$TMP" "$TARGET"
    /bin/rm -rf "$WORK"
    WORK=""
    if [ -n "$BUNDLE" ] && ! /usr/bin/codesign --force --deep --sign - "$BUNDLE"; then
        WORK=$(/usr/bin/mktemp -d "${TARGET}.agtmp.XXXXXXXX")
        /bin/cp -pP "$ROLLBACK_DIR/original" "$WORK/rollback"
        /bin/mv -fh "$WORK/rollback" "$TARGET"
        exit 1
    fi
    CREATED_BACKUP=0
    """

    nonisolated private static func performPatch(kind: TargetKind, path: String) -> Result<OpMessages, Error> {
        var out = OpMessages()

        // 1. Validate & compute patched bytes in memory BEFORE modifying disk or creating backups
        let patchedData: Data
        var originalBundleFile: Data?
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
                originalBundleFile = data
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
                originalBundleFile = Data(content.utf8)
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
        if canWriteDirectly {
            var createdBackup = false
            defer {
                if createdBackup { try? fm.removeItem(atPath: backupPath) }
            }
            if (try? fm.destinationOfSymbolicLink(atPath: backupPath)) != nil { return .failure(POSIXError(.ELOOP)) }
            if !fm.fileExists(atPath: backupPath) {
                do {
                    try fm.copyItem(atPath: resolvedPath, toPath: backupPath)
                    createdBackup = true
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
                if let bundle, let originalBundleFile {
                    let signRes = SystemOps.resignBundle(bundle)
                    if signRes.exitCode != 0 {
                        try SystemOps.atomicReplace(path: resolvedPath, data: originalBundleFile)
                        let errText = signRes.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                        return .failure(NSError(domain: "OpenAGManager", code: Int(signRes.exitCode), userInfo: [
                            NSLocalizedDescriptionKey: "Bundle re-sign failed: \(errText.isEmpty ? "exit \(signRes.exitCode)" : errText)"
                        ]))
                    }
                    SystemOps.removeQuarantine(bundle)
                    out.successes.append("Re-signed app bundle: \((bundle as NSString).lastPathComponent)")
                }
                createdBackup = false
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

            let bundlePath = bundle ?? ""
            let isBinaryFlag = (kind == .agy || kind == .manager) ? "1" : "0"
            let script = """
            set -e
            TARGET="$1"
            BACKUP="$2"
            STAGED="$3"
            IS_BIN="$4"
            BUNDLE="$5"
            umask 077
            [ -f "$TARGET" ] && [ ! -L "$TARGET" ] || exit 1
            [ -f "$STAGED" ] && [ ! -L "$STAGED" ] || exit 1
            [ ! -L "$BACKUP" ] || exit 1
            \(prepareReplacement)
            if [ ! -e "$BACKUP" ]; then
                /bin/cp -pP "$ROLLBACK_DIR/original" "$WORK/backup"
                /bin/mv -nh "$WORK/backup" "$BACKUP"
                [ ! -e "$WORK/backup" ] || exit 1
                CREATED_BACKUP=1
            fi
            /bin/cp -pP "$ROLLBACK_DIR/original" "$TMP"
            /bin/cat "$STAGED" > "$TMP"
            SUM=$(/usr/bin/shasum -a 256 < "$TMP")
            [ "${SUM%% *}" = "$6" ] || exit 1
            /bin/chmod ug-s "$TMP"
            if [ "$IS_BIN" = "1" ]; then
                /usr/bin/codesign --force --sign - "$TMP"
            fi
            \(commitReplacement)
            if [ -n "$BUNDLE" ]; then
                /usr/bin/xattr -dr com.apple.quarantine "$BUNDLE" 2>/dev/null || true
            fi
            """
            let res = SystemOps.runPrivilegedScript(
                script,
                args: [resolvedPath, backupPath, stagingURL.path, isBinaryFlag, bundlePath,
                       SHA256.hash(data: patchedData).map { String(format: "%02x", $0) }.joined()],
                timeout: 120
            )
            if res.exitCode != 0 {
                let errText = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                return .failure(NSError(domain: "OpenAGManager", code: Int(res.exitCode), userInfo: [
                    NSLocalizedDescriptionKey: "Privileged patch failed: \(errText.isEmpty ? "exit \(res.exitCode)" : errText)"
                ]))
            }
            if !bundlePath.isEmpty {
                out.successes.append("Re-signed app bundle (privileged): \((bundlePath as NSString).lastPathComponent)")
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
            if canWriteDirectly {
                do {
                    if (try? FileManager.default.destinationOfSymbolicLink(atPath: backupPath)) != nil { throw POSIXError(.ELOOP) }
                    let original = bundle != nil ? try Data(contentsOf: URL(fileURLWithPath: resolvedPath)) : nil
                    let bakData = try Data(contentsOf: URL(fileURLWithPath: backupPath))
                    try SystemOps.atomicReplace(path: resolvedPath, data: bakData)
                    if let bundle, let original {
                        if kind == .ide { SystemOps.clearIDECaches() }
                        let signRes = SystemOps.resignBundle(bundle)
                        if signRes.exitCode != 0 {
                            try SystemOps.atomicReplace(path: resolvedPath, data: original)
                            let errText = signRes.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                            return .failure(NSError(domain: "OpenAGManager", code: Int(signRes.exitCode), userInfo: [
                                NSLocalizedDescriptionKey: "Restore rolled back; bundle re-sign failed: \(errText.isEmpty ? "exit \(signRes.exitCode)" : errText)"
                            ]))
                        }
                    }
                    out.successes.append("Restored \(kind.title) from \((backupPath as NSString).lastPathComponent)")
                } catch {
                    return .failure(error)
                }
            } else {
                let bundlePath = bundle ?? ""
                let script = """
                set -e
                TARGET="$1"
                BACKUP="$2"
                BUNDLE="$3"
                umask 077
                [ -f "$TARGET" ] && [ ! -L "$TARGET" ] || exit 1
                [ -f "$BACKUP" ] && [ ! -L "$BACKUP" ] || exit 1
                \(Self.prepareReplacement)
                /bin/cp -pP "$BACKUP" "$TMP"
                [ ! -L "$TMP" ] || exit 1
                \(Self.commitReplacement)
                """
                let res = SystemOps.runPrivilegedScript(script, args: [resolvedPath, backupPath, bundlePath], timeout: 120)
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
