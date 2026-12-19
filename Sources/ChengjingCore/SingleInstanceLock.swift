import Foundation
import Darwin

/// Atomic per-user single-instance process lock using flock (Spec §09).
public final class SingleInstanceLock: @unchecked Sendable {
    private let lockURL: URL
    private var fd: Int32 = -1

    public init(lockURL: URL = AppMetadata.instanceLockURL) {
        self.lockURL = lockURL
    }

    deinit {
        release()
    }

    /// Returns true if this process is the sole owner of the lock.
    public func acquire() -> Bool {
        if fd >= 0 { return true }
        let dir = lockURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)

        let opened = open(lockURL.path, O_CREAT | O_RDWR, S_IRUSR | S_IWUSR)
        guard opened >= 0 else { return false }

        if flock(opened, LOCK_EX | LOCK_NB) != 0 {
            close(opened)
            return false
        }

        // Record PID for diagnostic clarity only.
        ftruncate(opened, 0)
        let pidString = "\(ProcessInfo.processInfo.processIdentifier)\n"
        _ = pidString.withCString { ptr in
            write(opened, ptr, strlen(ptr))
        }

        fd = opened
        return true
    }

    public func release() {
        guard fd >= 0 else { return }
        flock(fd, LOCK_UN)
        close(fd)
        fd = -1
    }
}
