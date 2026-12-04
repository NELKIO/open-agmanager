import Foundation
import Darwin
import CryptoKit

public struct ProcessResult: Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public init(exitCode: Int32, stdout: String, stderr: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

public enum SystemOps {
    private final class DataBox: @unchecked Sendable {
        var data = Data()
    }

    public static func runProcess(_ executable: String, arguments: [String], timeout: TimeInterval = 15) -> ProcessResult {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        let sem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in sem.signal() }

        do {
            try proc.run()
        } catch {
            return ProcessResult(exitCode: -1, stdout: "", stderr: error.localizedDescription)
        }

        // Drain stdout and stderr concurrently before waiting so >64KB output never deadlocks the pipe.
        let outBox = DataBox()
        let errBox = DataBox()
        let readGroup = DispatchGroup()
        let readQueue = DispatchQueue.global(qos: .userInitiated)

        readGroup.enter()
        readQueue.async {
            outBox.data = outPipe.fileHandleForReading.readDataToEndOfFile()
            readGroup.leave()
        }

        readGroup.enter()
        readQueue.async {
            errBox.data = errPipe.fileHandleForReading.readDataToEndOfFile()
            readGroup.leave()
        }

        if sem.wait(timeout: .now() + timeout) == .timedOut {
            proc.terminate()
            _ = readGroup.wait(timeout: .now() + 1)
            return ProcessResult(exitCode: -2, stdout: "", stderr: "Timed out")
        }

        _ = readGroup.wait(timeout: .now() + 5)
        return ProcessResult(
            exitCode: proc.terminationStatus,
            stdout: String(data: outBox.data, encoding: .utf8) ?? "",
            stderr: String(data: errBox.data, encoding: .utf8) ?? ""
        )
    }

    // MARK: - Discovery

    public static func discoverPath(for kind: TargetKind, customPath: String?) -> String? {
        if let custom = customPath?.trimmingCharacters(in: .whitespacesAndNewlines), !custom.isEmpty {
            return resolveCustomPath(custom, for: kind)
        }
        let fm = FileManager.default
        let home = fm.homeDirectoryForCurrentUser.path

        switch kind {
        case .agy:
            let candidates = [
                "\(home)/.local/bin/agy",
                "\(home)/bin/agy",
                "/usr/local/bin/agy",
                "/opt/homebrew/bin/agy",
                "/Applications/Gemini.app/Contents/Helpers/agy"
            ]
            for c in candidates {
                var isDir: ObjCBool = false
                if fm.fileExists(atPath: c, isDirectory: &isDir), !isDir.boolValue {
                    return c
                }
            }
            return nil

        case .ide:
            let candidates = [
                "/Applications/Antigravity.app/Contents/Resources/app/out/main.js",
                "\(home)/Applications/Antigravity.app/Contents/Resources/app/out/main.js"
            ]
            for c in candidates where fm.fileExists(atPath: c) {
                return c
            }
            return nil

        case .manager:
            let roots = [
                "/Applications/Antigravity.app",
                "\(home)/Applications/Antigravity.app",
                "/Applications/Antigravity Manager.app"
            ]
            for root in roots {
                if let found = findLanguageServer(in: root) {
                    return found
                }
            }
            return nil
        }
    }

    public static func resolveCustomPath(_ raw: String, for kind: TargetKind) -> String? {
        let fm = FileManager.default
        let expanded = (raw as NSString).expandingTildeInPath
        var isDir: ObjCBool = false
        guard fm.fileExists(atPath: expanded, isDirectory: &isDir) else { return nil }

        if !isDir.boolValue {
            return expanded
        }

        switch kind {
        case .ide:
            let candidate = (expanded as NSString).appendingPathComponent("Contents/Resources/app/out/main.js")
            return fm.fileExists(atPath: candidate) ? candidate : nil
        case .manager:
            return findLanguageServer(in: expanded)
        case .agy:
            let direct = (expanded as NSString).appendingPathComponent("agy")
            if fm.fileExists(atPath: direct) { return direct }
            let helper = (expanded as NSString).appendingPathComponent("Contents/Helpers/agy")
            if fm.fileExists(atPath: helper) { return helper }
            return nil
        }
    }

    private static func findLanguageServer(in root: String) -> String? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root) else { return nil }
        let directCandidates = [
            "\(root)/Contents/Resources/app/extensions/antigravity/bin/language_server_macos_arm",
            "\(root)/Contents/Resources/app/extensions/antigravity/bin/language_server_macos_x64",
            "\(root)/Contents/Resources/language_server",
            "\(root)/Contents/MacOS/language_server"
        ]
        for c in directCandidates where fm.fileExists(atPath: c) {
            return c
        }
        return nil
    }

    public static func findAppBundle(containing path: String) -> String? {
        var cur = URL(fileURLWithPath: path)
        while cur.path != "/" {
            if cur.pathExtension == "app" {
                return cur.path
            }
            cur.deleteLastPathComponent()
        }
        return nil
    }

    // MARK: - Metadata & Flags

    public static func fileSize(_ path: String) -> Int64 {
        let attrs = try? FileManager.default.attributesOfItem(atPath: path)
        return (attrs?[.size] as? Int64) ?? 0
    }

    public static func isWriteLocked(_ path: String) -> Bool {
        var st = stat()
        guard stat(path, &st) == 0 else { return false }
        return (st.st_flags & UInt32(UF_IMMUTABLE)) != 0
    }

    public static func isWritable(_ path: String) -> Bool {
        if isWriteLocked(path) { return false }
        return access(path, W_OK) == 0
    }

    public static func setWriteLock(_ path: String, locked: Bool) -> Result<Void, Error> {
        let flag = locked ? "uchg" : "nouchg"
        let res = runProcess("/usr/bin/chflags", arguments: [flag, path])
        if res.exitCode == 0 {
            return .success(())
        }
        let escapedPath = path.replacingOccurrences(of: "'", with: "'\\''")
        let shellCmd = "/usr/bin/chflags \(flag) '\(escapedPath)'"
        let osaEscaped = shellCmd.replacingOccurrences(of: "\\", with: "\\\\").replacingOccurrences(of: "\"", with: "\\\"")
        let adminRes = runProcess("/usr/bin/osascript", arguments: [
            "-e", "do shell script \"\(osaEscaped)\" with administrator privileges"
        ], timeout: 60)
        if adminRes.exitCode == 0 {
            return .success(())
        }
        let msg = (adminRes.stderr.isEmpty ? res.stderr : adminRes.stderr).trimmingCharacters(in: .whitespacesAndNewlines)
        return .failure(NSError(domain: "OpenAGManager", code: Int(adminRes.exitCode), userInfo: [
            NSLocalizedDescriptionKey: msg.isEmpty ? "chflags \(flag) failed" : msg
        ]))
    }

    public static func sha256Short(_ data: Data) -> String {
        let digest = SHA256.hash(data: data)
        let hex = digest.map { String(format: "%02x", $0) }.joined()
        return "\(hex.prefix(8))…\(hex.suffix(8))"
    }

    public static func formatBytes(_ bytes: Int64) -> String {
        let formatter = ByteCountFormatter()
        formatter.allowedUnits = [.useKB, .useMB, .useGB]
        formatter.countStyle = .file
        return formatter.string(fromByteCount: bytes)
    }

    public static func agyVersion(_ path: String) -> String? {
        let res = runProcess(path, arguments: ["--version"], timeout: 3)
        guard res.exitCode == 0 else { return nil }
        let line = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
            .components(separatedBy: .newlines).first?.trimmingCharacters(in: .whitespaces)
        return (line?.isEmpty == false) ? line : nil
    }

    public static func ideVersion(for mainJsPath: String) -> String? {
        guard let bundle = findAppBundle(containing: mainJsPath) else { return nil }
        let plistPath = (bundle as NSString).appendingPathComponent("Contents/Info.plist")
        guard let dict = NSDictionary(contentsOfFile: plistPath) else { return nil }
        return dict["CFBundleShortVersionString"] as? String
    }

    // MARK: - Atomic Write & Signing

    public static func atomicReplace(path: String, data: Data, mode: mode_t? = nil) throws {
        let url = URL(fileURLWithPath: path)
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmpName = ".\(url.lastPathComponent).agtmp.\(UUID().uuidString.prefix(8))"
        let tmpURL = dir.appendingPathComponent(tmpName)

        var origStat = stat()
        let hasOrig = stat(path, &origStat) == 0

        try data.write(to: tmpURL, options: [])
        if let mode {
            chmod(tmpURL.path, mode)
        } else if hasOrig {
            chmod(tmpURL.path, origStat.st_mode & 0o7777)
        } else {
            chmod(tmpURL.path, 0o755)
        }

        let fd = open(tmpURL.path, O_RDONLY)
        if fd >= 0 {
            fsync(fd)
            close(fd)
        }

        if rename(tmpURL.path, path) != 0 {
            let err = errno
            try? FileManager.default.removeItem(at: tmpURL)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err), userInfo: [
                NSLocalizedDescriptionKey: "rename failed: \(String(cString: strerror(err)))"
            ])
        }
    }

    public static func resignBinary(_ path: String) -> ProcessResult {
        runProcess("/usr/bin/codesign", arguments: ["--force", "--sign", "-", path], timeout: 30)
    }

    public static func resignBundle(_ appBundlePath: String) -> ProcessResult {
        runProcess("/usr/bin/codesign", arguments: ["--force", "--deep", "--sign", "-", appBundlePath], timeout: 60)
    }

    // MARK: - App Support Directory (with automatic migration from legacy OpenAGPatcher)

    private static let appSupportMigrationLock = NSLock()
    private nonisolated(unsafe) static var didCheckAppSupportMigration = false

    public static var appSupportDirectory: URL {
        let base = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask).first
            ?? FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Application Support")
        let target = base.appendingPathComponent("OpenAGManager", isDirectory: true)
        let legacy = base.appendingPathComponent("OpenAGPatcher", isDirectory: true)

        appSupportMigrationLock.lock()
        let shouldCheck = !didCheckAppSupportMigration
        didCheckAppSupportMigration = true
        appSupportMigrationLock.unlock()

        if shouldCheck {
            let fm = FileManager.default
            if !fm.fileExists(atPath: target.path), fm.fileExists(atPath: legacy.path) {
                try? fm.createDirectory(at: target, withIntermediateDirectories: true)
                if let items = try? fm.contentsOfDirectory(at: legacy, includingPropertiesForKeys: nil) {
                    for src in items {
                        let dst = target.appendingPathComponent(src.lastPathComponent)
                        if !fm.fileExists(atPath: dst.path) {
                            try? fm.copyItem(at: src, to: dst)
                            if src.pathExtension == "json" {
                                chmod(dst.path, 0o600)
                            }
                        }
                    }
                }
            }
        }
        return target
    }

    // MARK: - Launch at Login (macOS LaunchAgent)

    public static let launchAgentLabel = "com.nelkio.openagmanager.gui"

    public static func launchAgentURL(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> URL {
        homeDirectory
            .appendingPathComponent("Library/LaunchAgents", isDirectory: true)
            .appendingPathComponent("\(launchAgentLabel).plist")
    }

    public static func isLaunchAtLoginEnabled(homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser) -> Bool {
        FileManager.default.fileExists(atPath: launchAgentURL(homeDirectory: homeDirectory).path)
    }

    public static func setLaunchAtLogin(
        _ enabled: Bool,
        appPath: String = "/Applications/Open AGManager.app",
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) throws {
        let plistURL = launchAgentURL(homeDirectory: homeDirectory)
        if enabled {
            let dir = plistURL.deletingLastPathComponent()
            try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
            let plist: [String: Any] = [
                "Label": launchAgentLabel,
                "ProgramArguments": ["/usr/bin/open", "-g", "-a", appPath],
                "RunAtLoad": true,
                "KeepAlive": false
            ]
            let data = try PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0)
            try atomicReplace(path: plistURL.path, data: data, mode: 0o644)
        } else {
            if FileManager.default.fileExists(atPath: plistURL.path) {
                try FileManager.default.removeItem(at: plistURL)
            }
        }
    }

    public static func removeQuarantine(_ path: String) {
        _ = runProcess("/usr/bin/xattr", arguments: ["-dr", "com.apple.quarantine", path], timeout: 10)
    }

    public static func clearIDECaches() {
        let home = FileManager.default.homeDirectoryForCurrentUser.path
        let base = "\(home)/Library/Application Support/Antigravity IDE"
        for sub in ["CachedData", "Code Cache/js"] {
            let dir = "\(base)/\(sub)"
            if FileManager.default.fileExists(atPath: dir) {
                try? FileManager.default.removeItem(atPath: dir)
            }
        }
    }
}
