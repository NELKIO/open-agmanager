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
    private final class LockedDataBox: @unchecked Sendable {
        private let lock = NSLock()
        private var storage = Data()

        func set(_ data: Data) {
            lock.lock()
            storage = data
            lock.unlock()
        }

        func get() -> Data {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
    }

    public static func runProcess(_ executable: String, arguments: [String], stdin: Data? = nil, timeout: TimeInterval = 15) -> ProcessResult {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: executable)
        proc.arguments = arguments

        let outPipe = Pipe()
        let errPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = errPipe

        var inPipe: Pipe? = nil
        if stdin != nil {
            let p = Pipe()
            proc.standardInput = p
            inPipe = p
        }

        let sem = DispatchSemaphore(value: 0)
        proc.terminationHandler = { _ in sem.signal() }

        do {
            try proc.run()
        } catch {
            return ProcessResult(exitCode: -1, stdout: "", stderr: error.localizedDescription)
        }

        if let stdinData = stdin, let writeHandle = inPipe?.fileHandleForWriting {
            _ = fcntl(writeHandle.fileDescriptor, F_SETNOSIGPIPE, 1)
            DispatchQueue.global(qos: .userInitiated).async {
                try? writeHandle.write(contentsOf: stdinData)
                try? writeHandle.close()
            }
        }

        // Drain stdout and stderr concurrently before waiting so >64KB output never deadlocks the pipe.
        let outBox = LockedDataBox()
        let errBox = LockedDataBox()
        let readGroup = DispatchGroup()
        let readQueue = DispatchQueue.global(qos: .userInitiated)
        let outHandle = outPipe.fileHandleForReading
        let errHandle = errPipe.fileHandleForReading

        readGroup.enter()
        readQueue.async {
            let data = (try? outHandle.readToEnd()) ?? Data()
            outBox.set(data)
            readGroup.leave()
        }

        readGroup.enter()
        readQueue.async {
            let data = (try? errHandle.readToEnd()) ?? Data()
            errBox.set(data)
            readGroup.leave()
        }

        if sem.wait(timeout: .now() + timeout) == .timedOut {
            try? inPipe?.fileHandleForWriting.close()
            proc.terminate()
            if sem.wait(timeout: .now() + 1.5) == .timedOut {
                kill(proc.processIdentifier, SIGKILL)
                _ = sem.wait(timeout: .now() + 0.5)
            }
            try? outHandle.close()
            try? errHandle.close()
            _ = readGroup.wait(timeout: .now() + 1)
            return ProcessResult(exitCode: -2, stdout: "", stderr: "Timed out")
        }

        if readGroup.wait(timeout: .now() + 5) == .timedOut {
            try? outHandle.close()
            try? errHandle.close()
            _ = readGroup.wait(timeout: .now() + 1)
        } else {
            try? outHandle.close()
            try? errHandle.close()
        }
        return ProcessResult(
            exitCode: proc.terminationStatus,
            stdout: String(data: outBox.get(), encoding: .utf8) ?? "",
            stderr: String(data: errBox.get(), encoding: .utf8) ?? ""
        )
    }

    /// Runs a shell command prefix with administrator privileges via AppleScript, quoting each argument safely.
    public static func runPrivilegedShell(script: String, args: [String] = [], timeout: TimeInterval = 90) -> ProcessResult {
        var osaArgs: [String] = [
            "-e", "on run argv",
            "-e", "set cmd to item 1 of argv",
            "-e", "repeat with i from 2 to count of argv",
            "-e", "set cmd to cmd & \" \" & quoted form of (item i of argv)",
            "-e", "end repeat",
            "-e", "do shell script cmd with administrator privileges",
            "-e", "end run",
            "--",
            script
        ]
        osaArgs.append(contentsOf: args)
        return runProcess("/usr/bin/osascript", arguments: osaArgs, timeout: timeout)
    }

    /// Runs an arbitrary POSIX `/bin/sh -c` script with administrator privileges, passing `args` safely as `$1`, `$2`, ...
    public static func runPrivilegedScript(_ body: String, args: [String] = [], timeout: TimeInterval = 90) -> ProcessResult {
        var osaArgs: [String] = [
            "-e", "on run argv",
            "-e", "set cmd to \"/bin/sh -c \" & quoted form of (item 1 of argv) & \" _\"",
            "-e", "repeat with i from 2 to count of argv",
            "-e", "set cmd to cmd & \" \" & quoted form of (item i of argv)",
            "-e", "end repeat",
            "-e", "do shell script cmd with administrator privileges",
            "-e", "end run",
            "--",
            body
        ]
        osaArgs.append(contentsOf: args)
        return runProcess("/usr/bin/osascript", arguments: osaArgs, timeout: timeout)
    }

    public static func canonicalPath(_ path: String) -> String {
        URL(fileURLWithPath: path).resolvingSymlinksInPath().path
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
                if let path = validatedBinaryPath(c) { return path }
            }
            return nil

        case .ide:
            let candidates = [
                "/Applications/Antigravity.app/Contents/Resources/app/out/main.js",
                "\(home)/Applications/Antigravity.app/Contents/Resources/app/out/main.js"
            ]
            for c in candidates where fm.fileExists(atPath: c) {
                return canonicalPath(c)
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
                    return canonicalPath(found)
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
            return kind == .agy ? validatedBinaryPath(expanded) : canonicalPath(expanded)
        }

        switch kind {
        case .ide:
            let candidate = (expanded as NSString).appendingPathComponent("Contents/Resources/app/out/main.js")
            return fm.fileExists(atPath: candidate) ? canonicalPath(candidate) : nil
        case .manager:
            return findLanguageServer(in: expanded).map { canonicalPath($0) }
        case .agy:
            let direct = (expanded as NSString).appendingPathComponent("agy")
            if let path = validatedBinaryPath(direct) { return path }
            let helper = (expanded as NSString).appendingPathComponent("Contents/Helpers/agy")
            return validatedBinaryPath(helper)
        }
    }

    private static func findLanguageServer(in root: String) -> String? {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root) else { return nil }
        #if arch(x86_64)
        let directCandidates = [
            "\(root)/Contents/Resources/app/extensions/antigravity/bin/language_server_macos_x64",
            "\(root)/Contents/Resources/app/extensions/antigravity/bin/language_server_macos_arm",
            "\(root)/Contents/Resources/language_server",
            "\(root)/Contents/MacOS/language_server"
        ]
        #else
        let directCandidates = [
            "\(root)/Contents/Resources/app/extensions/antigravity/bin/language_server_macos_arm",
            "\(root)/Contents/Resources/app/extensions/antigravity/bin/language_server_macos_x64",
            "\(root)/Contents/Resources/language_server",
            "\(root)/Contents/MacOS/language_server"
        ]
        #endif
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
        let res = runProcess("/usr/bin/chflags", arguments: [flag, "--", path])
        if res.exitCode == 0 {
            return .success(())
        }
        let adminRes = runPrivilegedShell(script: "/usr/bin/chflags \(flag) --", args: [path], timeout: 60)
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

    /// Structural check only, not a signing or publisher trust decision. Never run a candidate to inspect it.
    public static func validatedBinaryPath(_ path: String) -> String? {
        let resolved = canonicalPath(path)
        let fd = open(resolved, O_RDONLY | O_NONBLOCK | O_CLOEXEC | O_NOFOLLOW)
        guard fd >= 0 else { return nil }
        defer { close(fd) }
        var info = stat()
        guard fstat(fd, &info) == 0, info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), info.st_size >= 32 else { return nil }
        func word(_ offset: Int64) -> UInt32? {
            var value: UInt32 = 0
            return pread(fd, &value, 4, offset) == 4 ? value : nil
        }
        func executable(at offset: Int64, length: Int64) -> Bool {
            guard length >= 32, offset <= info.st_size - length,
                  word(offset) == 0xfeedfacf, word(offset + 12) == 2, // MH_MAGIC_64, MH_EXECUTE
                  let bytes = word(offset + 20), bytes > 0 else { return false }
            return Int64(bytes) <= length - 32
        }
        if executable(at: 0, length: info.st_size) { return resolved }
        // Universal Mach-O: big-endian fat_header and fat_arch records.
        guard word(0)?.bigEndian == 0xcafebabe, let count = word(4)?.bigEndian, (1...64).contains(count) else { return nil }
        for index in 0..<Int64(count) {
            let base = 8 + index * 20
            guard let offset = word(base + 8)?.bigEndian, let size = word(base + 12)?.bigEndian,
                  executable(at: Int64(offset), length: Int64(size)) else { return nil }
        }
        return resolved
    }

    public static func agyVersion(_ path: String) -> String? {
        guard let binary = validatedBinaryPath(path) else { return nil }
        // Standalone builds without version metadata deliberately report an unknown version.
        return ideVersion(for: binary)
    }

    public static func ideVersion(for mainJsPath: String) -> String? {
        guard let bundle = findAppBundle(containing: mainJsPath) else { return nil }
        let plistPath = (bundle as NSString).appendingPathComponent("Contents/Info.plist")
        guard let dict = NSDictionary(contentsOfFile: plistPath) else { return nil }
        return dict["CFBundleShortVersionString"] as? String
    }

    // MARK: - Atomic Write & Signing

    public static func atomicReplace(path: String, data: Data, mode: mode_t? = nil, followSymlinks: Bool = false) throws {
        try atomicReplaceImpl(path: path, data: data, mode: mode, signBeforeRename: false, followSymlinks: followSymlinks)
    }

    /// Writes `data` to a sibling temp file, ad-hoc codesigns it, and only atomically renames it into place if signing succeeds.
    public static func atomicReplaceAndSign(path: String, data: Data, mode: mode_t? = nil, followSymlinks: Bool = true) throws {
        try atomicReplaceImpl(path: path, data: data, mode: mode, signBeforeRename: true, followSymlinks: followSymlinks)
    }

    private static func atomicReplaceImpl(path: String, data: Data, mode: mode_t?, signBeforeRename: Bool, followSymlinks: Bool,
                                          exclusive: Bool = false) throws {
        let resolvedPath = (followSymlinks && FileManager.default.fileExists(atPath: path)) ? canonicalPath(path) : path
        let url = URL(fileURLWithPath: resolvedPath)
        let dir = url.deletingLastPathComponent()
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        let tmpName = ".\(url.lastPathComponent).agtmp.\(UUID().uuidString.prefix(8))"
        let tmpURL = dir.appendingPathComponent(tmpName)

        var origStat = stat()
        let hasOrig = lstat(resolvedPath, &origStat) == 0
        if !followSymlinks && hasOrig && (origStat.st_mode & mode_t(S_IFMT)) == mode_t(S_IFLNK) {
            throw POSIXError(.ELOOP)
        }
        let targetMode: mode_t = mode ?? (hasOrig ? (origStat.st_mode & 0o0777) : 0o755)

        // Create temp file directly with targetMode (e.g. 0o600) + O_CLOEXEC|O_NOFOLLOW so secrets are never world-readable or leaked to child processes.
        let fd = open(tmpURL.path, O_WRONLY | O_CREAT | O_EXCL | O_CLOEXEC | O_NOFOLLOW, targetMode)
        guard fd >= 0 else {
            let err = errno
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err), userInfo: [
                NSLocalizedDescriptionKey: "open temp file failed: \(String(cString: strerror(err)))"
            ])
        }

        var writeError: Int32 = 0
        data.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var written = 0
            while written < data.count {
                let n = Darwin.write(fd, base.advanced(by: written), data.count - written)
                if n <= 0 {
                    if n < 0 && errno == EINTR { continue }
                    writeError = n == 0 ? EIO : errno
                    break
                }
                written += n
            }
        }

        if writeError == 0 && fchmod(fd, targetMode) != 0 { writeError = errno }
        if writeError == 0 && fsync(fd) != 0 { writeError = errno }
        if close(fd) != 0 && writeError == 0 { writeError = errno }

        if writeError != 0 {
            try? FileManager.default.removeItem(at: tmpURL)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(writeError), userInfo: [
                NSLocalizedDescriptionKey: "write failed: \(String(cString: strerror(writeError)))"
            ])
        }

        if signBeforeRename {
            let signRes = resignBinary(tmpURL.path)
            if signRes.exitCode != 0 {
                try? FileManager.default.removeItem(at: tmpURL)
                let msg = signRes.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                throw NSError(domain: "OpenAGManager", code: Int(signRes.exitCode), userInfo: [
                    NSLocalizedDescriptionKey: "codesign failed before install: \(msg.isEmpty ? "exit \(signRes.exitCode)" : msg)"
                ])
            }
        }

        let installed = exclusive ? renamex_np(tmpURL.path, resolvedPath, UInt32(RENAME_EXCL)) : rename(tmpURL.path, resolvedPath)
        if installed != 0 {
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
        appSupportMigrationLock.lock()
        defer { appSupportMigrationLock.unlock() }
        if !didCheckAppSupportMigration {
            do {
                try migrateAppSupport(in: base)
                didCheckAppSupportMigration = true
            } catch {
                // The compatibility getter cannot throw. Leave migration pending for the next access.
                NSLog("OpenAGManager: application support migration pending: %@", error.localizedDescription)
            }
        }
        return target
    }

    /// Retry incomplete migrations (including nested directories) without replacing any destination.
    public static func migrateAppSupport(in base: URL) throws {
        let target = base.appendingPathComponent("OpenAGManager", isDirectory: true)
        let legacy = base.appendingPathComponent("OpenAGPatcher", isDirectory: true)
        let marker = target.appendingPathComponent(".migration-v1-complete")
        let lock = try StoreLock(base.appendingPathComponent(".openag-migration"))
        defer { withExtendedLifetime(lock) {} }
        let fm = FileManager.default
        func fileType(_ url: URL) throws -> mode_t? {
            var info = stat()
            if lstat(url.path, &info) == 0 { return info.st_mode & mode_t(S_IFMT) }
            if errno == ENOENT { return nil }
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
        func ensureDirectory(_ url: URL) throws {
            if try fileType(url) == nil {
                try fm.createDirectory(at: url, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
            }
            let fd = open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard fd >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            defer { close(fd) }
            guard fchmod(fd, 0o700) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        }
        try ensureDirectory(target)
        if let type = try fileType(marker) {
            guard type == mode_t(S_IFREG) else { throw POSIXError(.EINVAL) }
            return
        }
        func copyMissing(from source: URL, to destination: URL) throws {
            for src in try fm.contentsOfDirectory(at: source, includingPropertiesForKeys: nil) {
                let dst = destination.appendingPathComponent(src.lastPathComponent)
                guard dst.path != marker.path else { continue }
                let existing = try fileType(dst)
                switch try fileType(src) {
                case mode_t(S_IFDIR):
                    if let existing, existing != mode_t(S_IFDIR) { throw POSIXError(.ENOTDIR) }
                    if existing == nil { try ensureDirectory(dst) }
                    try copyMissing(from: src, to: dst)
                case mode_t(S_IFREG):
                    if let existing {
                        guard existing == mode_t(S_IFREG) else { throw POSIXError(.EINVAL) }
                        continue
                    }
                    try atomicReplaceImpl(path: dst.path, data: Data(contentsOf: src), mode: 0o600,
                                          signBeforeRename: false, followSymlinks: false, exclusive: true)
                default:
                    // Never follow legacy symlinks or open devices, sockets or pipes.
                    continue
                }
            }
        }
        if let type = try fileType(legacy) {
            guard type == mode_t(S_IFDIR) else { throw POSIXError(.ENOTDIR) }
            try copyMissing(from: legacy, to: target)
        }
        try atomicReplace(path: marker.path, data: Data("1\n".utf8), mode: 0o600)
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
