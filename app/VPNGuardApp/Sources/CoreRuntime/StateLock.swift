import Darwin
import Foundation
import VPNGuardSchema

/// Re-entrant (per-thread), non-blocking exclusive `flock` with bounded timeout and inode verification.
///
/// Interoperates 1:1 with Python's `acquire_state_lock()` on the same `state.lock` file.
/// Body is strictly synchronous (`rethrows`) so GCD thread hops cannot break thread-local depth.
public enum StateLock {
    public enum LockError: Error, Equatable, CustomStringConvertible {
        case timedOut(TimeInterval)
        case openFailed(String, Int32)

        public var description: String {
            switch self {
            case .timedOut(let sec):
                return "Timed out waiting for VPNGuard state lock after \(Int(sec))s"
            case .openFailed(let path, let code):
                return "Failed to open state lock \(path): errno \(code)"
            }
        }
    }

    private static let depthKey = "com.vpnguard.stateLock.depth"

    private static var currentDepth: Int {
        get { (Thread.current.threadDictionary[depthKey] as? Int) ?? 0 }
        set { Thread.current.threadDictionary[depthKey] = max(0, newValue) }
    }

    public static func resolvePath(paths: VPNGuardPaths = .system, overridePath: String? = nil) -> String {
        if let overridePath, !overridePath.isEmpty {
            return overridePath
        }
        if paths.stateLockPath != VPNGuardPaths.system.stateLockPath {
            return paths.stateLockPath
        }
        if geteuid() == 0 {
            let runDir = paths.runDir
            let fm = FileManager.default
            if access(runDir, W_OK) == 0 || (!fm.fileExists(atPath: runDir) && access("/var/run", W_OK) == 0) {
                return paths.stateLockPath
            }
        }
        let tmp = NSTemporaryDirectory()
        return (tmp as NSString).appendingPathComponent("vpnguard_state_\(getuid()).lock")
    }

    /// Acquires the exclusive state lock for the duration of `body`.
    @discardableResult
    public static func withLock<T>(
        timeout: TimeInterval = 15.0,
        paths: VPNGuardPaths = .system,
        lockPath: String? = nil,
        _ body: () throws -> T
    ) throws -> T {
        let depth = currentDepth
        if depth > 0 {
            currentDepth = depth + 1
            defer { currentDepth = max(0, currentDepth - 1) }
            return try body()
        }

        let target = resolvePath(paths: paths, overridePath: lockPath)
        let parent = (target as NSString).deletingLastPathComponent
        if !parent.isEmpty {
            try? FileManager.default.createDirectory(atPath: parent, withIntermediateDirectories: true)
        }

        let effectiveTimeout = max(0.1, timeout)
        let deadline = monotonicNow() + effectiveTimeout
        let fd = try acquireVerifiedDescriptor(path: target, deadline: deadline, timeout: effectiveTimeout)

        currentDepth = 1
        defer {
            currentDepth = max(0, currentDepth - 1)
            if currentDepth == 0 {
                _ = flock(fd, LOCK_UN)
                close(fd)
            }
        }

        return try body()
    }

    private static func acquireVerifiedDescriptor(path: String, deadline: TimeInterval, timeout: TimeInterval) throws -> Int32 {
        while true {
            let fd = open(path, O_CREAT | O_RDWR | O_CLOEXEC | O_NOFOLLOW, 0o644)
            guard fd >= 0 else {
                throw LockError.openFailed(path, errno)
            }
            _ = fcntl(fd, F_SETFD, fcntl(fd, F_GETFD) | FD_CLOEXEC)

            var locked = false
            while true {
                if flock(fd, LOCK_EX | LOCK_NB) == 0 {
                    locked = true
                    break
                }
                let err = errno
                if err == EINTR { continue }
                if err == EWOULDBLOCK || err == EAGAIN {
                    if monotonicNow() >= deadline {
                        close(fd)
                        throw LockError.timedOut(timeout)
                    }
                    usleep(50_000)
                    continue
                }
                close(fd)
                throw LockError.openFailed(path, err)
            }

            if locked {
                // Verify inode matches the current path (guards against unlink/recreate races).
                var fdStat = stat()
                var pathStat = stat()
                if fstat(fd, &fdStat) == 0 && stat(path, &pathStat) == 0 &&
                    fdStat.st_ino == pathStat.st_ino && fdStat.st_dev == pathStat.st_dev {
                    return fd
                }
                _ = flock(fd, LOCK_UN)
                close(fd)
                if monotonicNow() >= deadline {
                    throw LockError.timedOut(timeout)
                }
            }
        }
    }

    private static func monotonicNow() -> TimeInterval {
        var ts = timespec()
        clock_gettime(CLOCK_MONOTONIC, &ts)
        return TimeInterval(ts.tv_sec) + TimeInterval(ts.tv_nsec) / 1_000_000_000.0
    }
}
