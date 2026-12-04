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

    init(autoScan: Bool = true) {
        log(.info, "Open AGManager v2.2 (Native Swift) ready.")
        if autoScan {
            Task { await rescanAll() }
        }
    }

    func customPath(for kind: TargetKind) -> String? {
        UserDefaults.standard.string(forKey: defaultsPrefix + kind.rawValue)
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
        isScanning = true
        for kind in TargetKind.allCases {
            states[kind]?.status = .scanning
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
            states[state.kind] = state
        }
        isScanning = false
    }

    func rescan(kind: TargetKind) async {
        states[kind]?.status = .scanning
        let custom = customPath(for: kind)
        let state = await Task.detached(priority: .userInitiated) {
            Self.probeSync(kind: kind, customPath: custom)
        }.value
        states[kind] = state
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
        guard !isBusy, let state = states[kind], let path = state.path else { return }
        isBusy = true
        defer { isBusy = false }

        log(.step, "Patching \(kind.title): \(path)")

        let outcome: Result<[String], Error> = await Task.detached(priority: .userInitiated) {
            Self.performPatch(kind: kind, path: path)
        }.value

        switch outcome {
        case .success(let messages):
            for m in messages { log(.success, m) }
        case .failure(let error):
            log(.error, "Patch failed: \(error.localizedDescription)")
        }

        await rescan(kind: kind)
    }

    nonisolated private static func performPatch(kind: TargetKind, path: String) -> Result<[String], Error> {
        var messages: [String] = []
        let wasLocked = SystemOps.isWriteLocked(path)

        if wasLocked {
            if case .failure(let err) = SystemOps.setWriteLock(path, locked: false) {
                return .failure(err)
            }
            messages.append("Temporarily unlocked uchg for patching")
        }

        defer {
            if wasLocked {
                _ = SystemOps.setWriteLock(path, locked: true)
            }
        }

        let backupPath = path + kind.backupExtension
        let fm = FileManager.default
        if !fm.fileExists(atPath: backupPath) {
            do {
                try fm.copyItem(atPath: path, toPath: backupPath)
                messages.append("Backup created: \((backupPath as NSString).lastPathComponent)")
            } catch {
                return .failure(error)
            }
        }

        switch kind {
        case .agy:
            do {
                var data = try Data(contentsOf: URL(fileURLWithPath: path))
                let hashBefore = SystemOps.sha256Short(data)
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
                            messages.append("Applied \(m.gateName) @ 0x\(String(off, radix: 16))")
                            applied += 1
                        }
                    }
                }
                if applied == 0 {
                    messages.append("Already patched — no byte changes needed")
                    return .success(messages)
                }

                try SystemOps.atomicReplace(path: path, data: data)
                let signRes = SystemOps.resignBinary(path)
                if signRes.exitCode != 0 {
                    return .failure(NSError(domain: "OpenAGManager", code: Int(signRes.exitCode), userInfo: [
                        NSLocalizedDescriptionKey: "codesign failed: \(signRes.stderr)"
                    ]))
                }
                let hashAfter = SystemOps.sha256Short(try Data(contentsOf: URL(fileURLWithPath: path)))
                messages.append("Ad-hoc signed · \(hashBefore) -> \(hashAfter)")
                if wasLocked { messages.append("Re-applied write lock (uchg)") }
                return .success(messages)
            } catch {
                return .failure(error)
            }

        case .manager:
            do {
                var data = try Data(contentsOf: URL(fileURLWithPath: path))
                let hashBefore = SystemOps.sha256Short(data)
                guard let match = Gates.managerGates.lazy.compactMap({ $0.evaluate(in: data) }).first else {
                    return .failure(NSError(domain: "OpenAGManager", code: 1, userInfo: [
                        NSLocalizedDescriptionKey: "No matching gate signature found in manager binary"
                    ]))
                }
                switch match.kind {
                case .patched:
                    messages.append("Already patched (\(match.gateName))")
                    return .success(messages)
                case .unpatched(let offsets):
                    for off in offsets {
                        data.replaceSubrange(off..<(off + match.fixBytes.count), with: match.fixBytes)
                        messages.append("Applied \(match.gateName) @ 0x\(String(off, radix: 16))")
                    }
                }
                try SystemOps.atomicReplace(path: path, data: data)
                let signRes = SystemOps.resignBinary(path)
                if signRes.exitCode != 0 {
                    return .failure(NSError(domain: "OpenAGManager", code: Int(signRes.exitCode), userInfo: [
                        NSLocalizedDescriptionKey: "codesign failed: \(signRes.stderr)"
                    ]))
                }
                let hashAfter = SystemOps.sha256Short(try Data(contentsOf: URL(fileURLWithPath: path)))
                messages.append("Ad-hoc signed · \(hashBefore) -> \(hashAfter)")
                if wasLocked { messages.append("Re-applied write lock (uchg)") }
                return .success(messages)
            } catch {
                return .failure(error)
            }

        case .ide:
            do {
                let content = try String(contentsOfFile: path, encoding: .utf8)
                if content.contains(Gates.ideDone) {
                    messages.append("Already patched")
                    return .success(messages)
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
                try SystemOps.atomicReplace(path: path, data: Data(patched.utf8))
                messages.append("Patched \(count) occurrence(s) in main.js")
                SystemOps.clearIDECaches()
                if let bundle = SystemOps.findAppBundle(containing: path) {
                    SystemOps.removeQuarantine(bundle)
                    let signRes = SystemOps.resignBundle(bundle)
                    if signRes.exitCode == 0 {
                        messages.append("Re-signed app bundle: \((bundle as NSString).lastPathComponent)")
                    }
                }
                if wasLocked { messages.append("Re-applied write lock (uchg)") }
                return .success(messages)
            } catch {
                return .failure(error)
            }
        }
    }

    // MARK: - Restore

    func restore(kind: TargetKind) async {
        guard !isBusy, let state = states[kind], let path = state.path else { return }
        let backupPath = path + kind.backupExtension
        guard FileManager.default.fileExists(atPath: backupPath) else {
            log(.warning, "No backup found for \(kind.title)")
            return
        }

        isBusy = true
        defer { isBusy = false }
        log(.step, "Restoring \(kind.title) from backup…")

        let outcome: Result<String, Error> = await Task.detached(priority: .userInitiated) {
            let wasLocked = SystemOps.isWriteLocked(path)
            if wasLocked {
                if case .failure(let err) = SystemOps.setWriteLock(path, locked: false) {
                    return .failure(err)
                }
            }
            defer {
                if wasLocked { _ = SystemOps.setWriteLock(path, locked: true) }
            }
            do {
                let bakData = try Data(contentsOf: URL(fileURLWithPath: backupPath))
                try SystemOps.atomicReplace(path: path, data: bakData)
                if kind == .ide, let bundle = SystemOps.findAppBundle(containing: path) {
                    SystemOps.clearIDECaches()
                    _ = SystemOps.resignBundle(bundle)
                }
                return .success("Restored \(kind.title) from \((backupPath as NSString).lastPathComponent)")
            } catch {
                return .failure(error)
            }
        }.value

        switch outcome {
        case .success(let msg): log(.success, msg)
        case .failure(let err): log(.error, "Restore failed: \(err.localizedDescription)")
        }

        await rescan(kind: kind)
    }

    // MARK: - Write Lock

    func toggleWriteLock(kind: TargetKind) async {
        guard !isBusy, let state = states[kind], let path = state.path else { return }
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
