import Darwin
import Foundation

/// Keep the lock on a stable sibling: atomic replacement changes the store's inode.
public final class StoreLock {
    private let fd: Int32

    public convenience init(_ fileURL: URL) throws {
        try self.init(fileURL, timeout: nil, isCancelled: nil)
    }

    /// Timeout is measured on a monotonic clock. Zero makes a single nonblocking attempt.
    /// A nil timeout with a cancellation check waits indefinitely but remains interruptible.
    public init(_ fileURL: URL, timeout: TimeInterval?, isCancelled: (() -> Bool)? = { Task.isCancelled }) throws {
        if let timeout, !timeout.isFinite || timeout < 0 { throw POSIXError(.EINVAL) }
        let start = DispatchTime.now().uptimeNanoseconds
        func remaining() -> TimeInterval {
            guard let timeout else { return .infinity }
            return timeout - Double(DispatchTime.now().uptimeNanoseconds - start) / 1e9
        }
        guard fileURL.isFileURL else { throw POSIXError(.EINVAL) }
        try FileManager.default.createDirectory(
            at: fileURL.deletingLastPathComponent(),
            withIntermediateDirectories: true,
            attributes: [.posixPermissions: 0o700]
        )
        let path = fileURL.appendingPathExtension("lock").path
        let descriptor = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK, 0o600)
        guard descriptor >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        do {
            var info = stat()
            guard fstat(descriptor, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            guard info.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw POSIXError(.EINVAL) }
            let polling = timeout != nil || isCancelled != nil
            var retry = false
            while true {
                if isCancelled?() == true { throw CancellationError() }
                if retry && remaining() <= 0 { throw POSIXError(.ETIMEDOUT) }
                if flock(descriptor, polling ? LOCK_EX | LOCK_NB : LOCK_EX) == 0 { break }
                let code = errno
                retry = true
                if code == EINTR { continue }
                guard polling, code == EWOULDBLOCK else { throw POSIXError(POSIXErrorCode(rawValue: code) ?? .EIO) }
                let delay = min(0.025, remaining())
                guard delay > 0 else { throw POSIXError(.ETIMEDOUT) }
                usleep(useconds_t(ceil(delay * 1_000_000)))
            }
        } catch {
            close(descriptor)
            throw error
        }
        fd = descriptor
    }

    deinit {
        close(fd)
    }
}
