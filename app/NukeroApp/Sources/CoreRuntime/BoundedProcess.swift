import Darwin
import Foundation

@_silgen_name("_NSGetEnviron")
private func nukeroGetEnviron() -> UnsafeMutablePointer<UnsafeMutablePointer<UnsafeMutablePointer<CChar>?>?>

/// Result of one external command.
public struct CommandOutput: Equatable, Sendable {
    public let status: Int32
    public let stdout: String
    public let stderr: String
    public let timedOut: Bool

    public init(status: Int32, stdout: String, stderr: String = "", timedOut: Bool = false) {
        self.status = status
        self.stdout = stdout
        self.stderr = stderr
        self.timedOut = timedOut
    }

    public var succeeded: Bool { status == 0 && !timedOut }
}

/// Runs system tools; tests inject a fake.
public protocol CommandRunner: Sendable {
    /// Opt in only when independent commands may overlap safely.
    var allowsConcurrentCommands: Bool { get }
    func run(_ path: String, _ args: [String], timeout: TimeInterval) -> CommandOutput
    func run(_ path: String, _ args: [String], stdin: Data?, timeout: TimeInterval) -> CommandOutput
}

extension CommandRunner {
    public var allowsConcurrentCommands: Bool { false }

    public func run(_ path: String, _ args: [String], stdin: Data?, timeout: TimeInterval) -> CommandOutput {
        run(path, args, timeout: timeout)
    }

    /// Runs `path` directly as root, or via `/usr/bin/sudo -n` when unprivileged.
    public func runPrivileged(_ path: String, _ args: [String], timeout: TimeInterval = 10.0) -> CommandOutput {
        if geteuid() == 0 {
            return run(path, args, timeout: timeout)
        }
        return run("/usr/bin/sudo", ["-n", path] + args, timeout: timeout)
    }
}

/// `posix_spawn`-based subprocess runner with mandatory timeout, dedicated process group
/// (`POSIX_SPAWN_SETPGROUP`), deadlock-free `poll()` I/O draining, and `kill(-pgid, SIGKILL)` on timeout.
///
/// Replaces `Foundation.Process` across all `*Core` modules (no `Process()` calls, no orphan grandchildren).
public struct BoundedProcess: CommandRunner, Sendable {
    public var allowsConcurrentCommands: Bool { true }
    public let maxOutputBytes: Int

    public init(maxOutputBytes: Int = 512 * 1024) {
        self.maxOutputBytes = maxOutputBytes
    }

    public func run(_ path: String, _ args: [String], timeout: TimeInterval) -> CommandOutput {
        run(path, args, stdin: nil, timeout: timeout)
    }

    public func run(_ path: String, _ args: [String], stdin: Data?, timeout: TimeInterval) -> CommandOutput {
        var outPipe: [Int32] = [-1, -1]
        var errPipe: [Int32] = [-1, -1]
        var inPipe: [Int32] = [-1, -1]

        guard pipe(&outPipe) == 0 else {
            return CommandOutput(status: -1, stdout: "", stderr: "pipe(stdout) failed: errno \(errno)")
        }
        guard pipe(&errPipe) == 0 else {
            close(outPipe[0]); close(outPipe[1])
            return CommandOutput(status: -1, stdout: "", stderr: "pipe(stderr) failed: errno \(errno)")
        }

        let hasStdin = stdin != nil
        if hasStdin {
            guard pipe(&inPipe) == 0 else {
                close(outPipe[0]); close(outPipe[1])
                close(errPipe[0]); close(errPipe[1])
                return CommandOutput(status: -1, stdout: "", stderr: "pipe(stdin) failed: errno \(errno)")
            }
        }

        _ = fcntl(outPipe[0], F_SETFD, FD_CLOEXEC)
        _ = fcntl(errPipe[0], F_SETFD, FD_CLOEXEC)
        if hasStdin {
            _ = fcntl(inPipe[1], F_SETFD, FD_CLOEXEC)
        }

        var fileActions: posix_spawn_file_actions_t?
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        if hasStdin {
            posix_spawn_file_actions_adddup2(&fileActions, inPipe[0], STDIN_FILENO)
            posix_spawn_file_actions_addclose(&fileActions, inPipe[0])
            posix_spawn_file_actions_addclose(&fileActions, inPipe[1])
        } else {
            posix_spawn_file_actions_addopen(&fileActions, STDIN_FILENO, "/dev/null", O_RDONLY, 0)
        }
        posix_spawn_file_actions_adddup2(&fileActions, outPipe[1], STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, errPipe[1], STDERR_FILENO)
        posix_spawn_file_actions_addclose(&fileActions, outPipe[0])
        posix_spawn_file_actions_addclose(&fileActions, outPipe[1])
        posix_spawn_file_actions_addclose(&fileActions, errPipe[0])
        posix_spawn_file_actions_addclose(&fileActions, errPipe[1])

        var attrs: posix_spawnattr_t?
        posix_spawnattr_init(&attrs)
        defer { posix_spawnattr_destroy(&attrs) }
        let flags = Int16(POSIX_SPAWN_SETPGROUP | POSIX_SPAWN_CLOEXEC_DEFAULT)
        posix_spawnattr_setflags(&attrs, flags)
        posix_spawnattr_setpgroup(&attrs, 0)

        let argvStrings = [path] + args
        var cArgs: [UnsafeMutablePointer<CChar>?] = argvStrings.map { strdup($0) }
        cArgs.append(nil)
        defer {
            for ptr in cArgs where ptr != nil {
                free(ptr)
            }
        }

        let envPtr = nukeroGetEnviron().pointee

        var pid: pid_t = 0
        let spawnErr: Int32 = cArgs.withUnsafeMutableBufferPointer { argvBuf in
            posix_spawn(&pid, path, &fileActions, &attrs, argvBuf.baseAddress, envPtr)
        }

        // Close child-side descriptors in parent
        close(outPipe[1])
        close(errPipe[1])
        if hasStdin { close(inPipe[0]) }

        guard spawnErr == 0 else {
            close(outPipe[0])
            close(errPipe[0])
            if hasStdin { close(inPipe[1]) }
            return CommandOutput(status: -1, stdout: "", stderr: "cannot launch \(path): errno \(spawnErr)")
        }

        // Non-blocking I/O on parent endpoints
        setNonBlocking(outPipe[0])
        setNonBlocking(errPipe[0])
        if hasStdin { setNonBlocking(inPipe[1]) }

        var outFd: Int32 = outPipe[0]
        var errFd: Int32 = errPipe[0]
        var inFd: Int32 = hasStdin ? inPipe[1] : -1
        let stdinBytes = stdin ?? Data()
        var stdinOffset = 0
        if hasStdin && stdinBytes.isEmpty {
            close(inFd)
            inFd = -1
        }

        var outData = Data()
        var errData = Data()
        var readBuf = [UInt8](repeating: 0, count: 8192)

        let effectiveTimeout = max(0.05, timeout)
        let deadline = monotonicNow() + effectiveTimeout
        var timedOut = false

        while outFd >= 0 || errFd >= 0 || inFd >= 0 {
            let remaining = deadline - monotonicNow()
            if remaining <= 0 {
                timedOut = true
                break
            }

            var pollFds: [pollfd] = []
            if outFd >= 0 { pollFds.append(pollfd(fd: outFd, events: Int16(POLLIN), revents: 0)) }
            if errFd >= 0 { pollFds.append(pollfd(fd: errFd, events: Int16(POLLIN), revents: 0)) }
            if inFd >= 0 { pollFds.append(pollfd(fd: inFd, events: Int16(POLLOUT), revents: 0)) }

            let waitMs = Int32(min(500.0, max(1.0, remaining * 1000.0)))
            let ready = poll(&pollFds, nfds_t(pollFds.count), waitMs)
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if ready == 0 {
                continue
            }

            for pfd in pollFds {
                if pfd.fd == outFd {
                    if (pfd.revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                        drainRead(fd: &outFd, into: &outData, buffer: &readBuf, cap: maxOutputBytes)
                    }
                } else if pfd.fd == errFd {
                    if (pfd.revents & Int16(POLLIN | POLLHUP | POLLERR)) != 0 {
                        drainRead(fd: &errFd, into: &errData, buffer: &readBuf, cap: maxOutputBytes)
                    }
                } else if pfd.fd == inFd {
                    if (pfd.revents & Int16(POLLERR | POLLHUP)) != 0 {
                        close(inFd); inFd = -1
                    } else if (pfd.revents & Int16(POLLOUT)) != 0 {
                        writeStdinChunk(fd: &inFd, data: stdinBytes, offset: &stdinOffset)
                    }
                }
            }
        }

        if outFd >= 0 { close(outFd) }
        if errFd >= 0 { close(errFd) }
        if inFd >= 0 { close(inFd) }

        var rawStatus: Int32 = 0
        if timedOut {
            // Kill the entire process group so grandchildren (e.g. nukero-awg probe) cannot survive.
            _ = kill(-pid, SIGKILL)
            _ = kill(pid, SIGKILL)
            while waitpid(pid, &rawStatus, 0) < 0 && errno == EINTR {}
            let stdout = String(decoding: outData, as: UTF8.self)
            return CommandOutput(
                status: -1,
                stdout: stdout,
                stderr: "\(path) timed out after \(Int(ceil(effectiveTimeout))) s",
                timedOut: true
            )
        }

        // Wait for process exit with remaining timeout budget (exponential backoff 0.5 ms -> 10 ms)
        var sleepUs: useconds_t = 500
        while true {
            let wp = waitpid(pid, &rawStatus, WNOHANG)
            if wp == pid { break }
            if wp < 0 {
                if errno == EINTR { continue }
                break
            }
            if monotonicNow() >= deadline {
                timedOut = true
                _ = kill(-pid, SIGKILL)
                _ = kill(pid, SIGKILL)
                while waitpid(pid, &rawStatus, 0) < 0 && errno == EINTR {}
                break
            }
            usleep(sleepUs)
            sleepUs = min(10_000, sleepUs * 2)
        }

        let stdout = String(decoding: outData, as: UTF8.self)
        let stderr = String(decoding: errData, as: UTF8.self)
        if timedOut {
            return CommandOutput(
                status: -1,
                stdout: stdout,
                stderr: "\(path) timed out after \(Int(ceil(effectiveTimeout))) s",
                timedOut: true
            )
        }

        let exitCode: Int32
        if (rawStatus & 0x7f) == 0 {
            exitCode = (rawStatus >> 8) & 0xff
        } else {
            exitCode = 128 + (rawStatus & 0x7f)
        }
        return CommandOutput(status: exitCode, stdout: stdout, stderr: stderr, timedOut: false)
    }

    private func setNonBlocking(_ fd: Int32) {
        let cur = fcntl(fd, F_GETFL, 0)
        if cur >= 0 {
            _ = fcntl(fd, F_SETFL, cur | O_NONBLOCK)
        }
    }

    private func drainRead(fd: inout Int32, into data: inout Data, buffer: inout [UInt8], cap: Int) {
        while fd >= 0 {
            let n = buffer.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.read(fd, base, raw.count)
            }
            if n > 0 {
                if data.count < cap {
                    let take = min(n, cap - data.count)
                    data.append(contentsOf: buffer[0..<take])
                }
            } else if n == 0 {
                close(fd)
                fd = -1
            } else {
                if errno == EINTR { continue }
                if errno == EAGAIN || errno == EWOULDBLOCK { break }
                close(fd)
                fd = -1
            }
        }
    }

    private func writeStdinChunk(fd: inout Int32, data: Data, offset: inout Int) {
        guard fd >= 0 else { return }
        data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else {
                close(fd); fd = -1
                return
            }
            while offset < raw.count && fd >= 0 {
                let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
                if n > 0 {
                    offset += n
                } else if n < 0 {
                    if errno == EINTR { continue }
                    if errno == EAGAIN || errno == EWOULDBLOCK { break }
                    close(fd); fd = -1
                } else {
                    close(fd); fd = -1
                }
            }
            if offset >= raw.count && fd >= 0 {
                close(fd); fd = -1
            }
        }
    }

    private func monotonicNow() -> TimeInterval {
        var ts = timespec()
        clock_gettime(CLOCK_MONOTONIC, &ts)
        return TimeInterval(ts.tv_sec) + TimeInterval(ts.tv_nsec) / 1_000_000_000.0
    }
}
