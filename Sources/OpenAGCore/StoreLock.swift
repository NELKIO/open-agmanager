import Darwin
import Foundation

/// Keep the lock on a stable sibling: atomic replacement changes the store's inode.
final class StoreLock {
    private let fd: Int32

    init(_ fileURL: URL) throws {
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
            while flock(descriptor, LOCK_EX) != 0 {
                if errno != EINTR { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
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
