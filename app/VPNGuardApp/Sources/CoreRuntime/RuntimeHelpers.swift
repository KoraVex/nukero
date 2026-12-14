import Darwin
import Foundation
import VPNGuardSchema

/// Reads UTF-8 stdin payload with a strict upper bound to prevent DoS (matches `read_stdin_bounded`).
public enum BoundedStdin {
    public enum ReadError: Error, Equatable, CustomStringConvertible {
        case tooLarge(Int)
        case empty
        case invalidUTF8
        case ioError(Int32)

        public var description: String {
            switch self {
            case .tooLarge(let limit):
                return "Stdin payload exceeds maximum allowed size (\(limit) bytes)"
            case .empty:
                return "Stdin payload is empty"
            case .invalidUTF8:
                return "Stdin payload is not valid UTF-8"
            case .ioError(let code):
                return "Failed to read stdin: errno \(code)"
            }
        }
    }

    public static func read(fd: Int32 = STDIN_FILENO, maxBytes: Int = VPNGuardConstants.maxStdinBytes) throws -> String {
        var data = Data()
        var buf = [UInt8](repeating: 0, count: 8192)
        let cap = maxBytes + 1

        while data.count < cap {
            let toRead = min(buf.count, cap - data.count)
            let n = buf.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.read(fd, base, toRead)
            }
            if n > 0 {
                data.append(contentsOf: buf[0..<n])
            } else if n == 0 {
                break
            } else {
                if errno == EINTR { continue }
                throw ReadError.ioError(errno)
            }
        }

        if data.count > maxBytes {
            throw ReadError.tooLarge(maxBytes)
        }
        guard let decoded = String(data: data, encoding: .utf8) else {
            throw ReadError.invalidUTF8
        }
        let trimmed = decoded.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else {
            throw ReadError.empty
        }
        return trimmed
    }
}

/// Shared log rotation enforcing the `0640` ceiling (`LOG_MAX_MODE`) regardless of umask.
public enum LogRotation {
    public static let maxMode: mode_t = VPNGuardConstants.logMaxMode

    /// Rotates a daemon log (`<path>` -> `<path>.1`) strictly BEFORE `launchctl bootstrap/kickstart`.
    /// Matches `rotate_log_if_needed()` in `src/vpnguard_core/system.py`.
    @discardableResult
    public static func rotateDaemonLogIfNeeded(
        path: String,
        maxBytes: UInt64 = VPNGuardConstants.logRotateMaxBytes,
        ownerUser: String? = nil,
        groupName: String? = nil
    ) -> Bool {
        var st = stat()
        guard lstat(path, &st) == 0 else { return false }
        guard UInt64(max(0, st.st_size)) > maxBytes else { return false }

        let oldMode = st.st_mode & 0o7777
        let clamped = oldMode & maxMode
        let mode: mode_t = clamped != 0 ? clamped : maxMode

        let rotated = path + ".1"
        guard rename(path, rotated) == 0 else { return false }
        _ = chmod(rotated, mode)

        let fd = open(path, O_CREAT | O_WRONLY | O_TRUNC | O_NOFOLLOW | O_CLOEXEC, mode)
        guard fd >= 0 else { return false }
        _ = fchmod(fd, mode)
        close(fd)

        if ownerUser != nil || groupName != nil {
            let uid = AtomicFile.resolveUid(userName: ownerUser)
            let gid = AtomicFile.resolveGid(groupName: groupName)
            _ = chown(path, uid, gid)
        }
        return true
    }

    /// Copy-and-truncate rotation for long-lived launchd daemons (`vpnguard-netwatch`) that keep stdout open.
    @discardableResult
    public static func rotateInPlaceIfNeeded(path: String, maxBytes: UInt64) -> Bool {
        let fm = FileManager.default
        guard let attrs = try? fm.attributesOfItem(atPath: path),
              let size = (attrs[.size] as? NSNumber)?.uint64Value,
              size > maxBytes else { return false }
        let backup = path + ".1"
        try? fm.removeItem(atPath: backup)
        guard (try? fm.copyItem(atPath: path, toPath: backup)) != nil else { return false }
        _ = chmod(backup, maxMode)
        _ = truncate(path, 0)
        return true
    }
}

/// Persistent desired protection state (`/var/db/vpnguard/desired_state`: `"on"` or `"off"`).
public enum DesiredState {
    public enum Value: String, Equatable, Sendable {
        case on
        case off
    }

    public enum StateError: Error, Equatable, CustomStringConvertible {
        case invalid(String)
        public var description: String {
            if case .invalid(let raw) = self { return "Invalid desired_state: \(raw)" }
            return "Invalid desired_state"
        }
    }

    public static func read(paths: VPNGuardPaths = .system, statePath: String? = nil) -> Value {
        let target = statePath ?? paths.desiredStatePath
        guard let raw = try? String(contentsOfFile: target, encoding: .utf8) else {
            return .on
        }
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        return Value(rawValue: cleaned) ?? .on
    }

    public static func write(_ value: Value, paths: VPNGuardPaths = .system, statePath: String? = nil) throws {
        let target = statePath ?? paths.desiredStatePath
        try AtomicFile.writeText("\(value.rawValue)\n", to: target, mode: 0o644)
    }

    public static func write(raw: String, paths: VPNGuardPaths = .system, statePath: String? = nil) throws {
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
        guard let val = Value(rawValue: cleaned) else {
            throw StateError.invalid(raw)
        }
        try write(val, paths: paths, statePath: statePath)
    }
}

/// System `launchctl` helpers and macOS notification helper (`osascript` via `on run argv`).
public enum Launchctl {
    public static let binary = "/bin/launchctl"

    public static func setServiceEnabled(_ serviceTarget: String, enabled: Bool, runner: CommandRunner = BoundedProcess()) {
        let subcmd = enabled ? "enable" : "disable"
        _ = runner.run(binary, [subcmd, serviceTarget], timeout: 10)
    }

    public static func bootout(service: String, timeout: TimeInterval = 15, runner: CommandRunner = BoundedProcess()) {
        _ = runner.run(binary, ["bootout", service], timeout: timeout)
    }

    public static func startOrRestart(
        service: String,
        plistPath: String,
        timeout: TimeInterval = 15,
        runner: CommandRunner = BoundedProcess()
    ) -> (ok: Bool, error: String) {
        let probe = runner.run(binary, ["print", service], timeout: 5)
        let isLoaded = probe.succeeded

        if !isLoaded {
            let res = runner.run(binary, ["bootstrap", "system", plistPath], timeout: timeout)
            if res.succeeded {
                return (true, "")
            }
            if res.timedOut {
                return (false, "launchctl bootstrap \(service) timed out after \(Int(timeout))s")
            }
            let err = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                ? (res.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "bootstrap exited \(res.status)" : res.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
                : res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
            let lowered = err.lowercased()
            if !lowered.contains("already") && !lowered.contains("in progress") {
                return (false, "launchctl bootstrap \(service): \(err)")
            }
        }

        let res = runner.run(binary, ["kickstart", "-k", service], timeout: timeout)
        if res.succeeded {
            return (true, "")
        }
        if res.timedOut {
            return (false, "launchctl kickstart \(service) timed out after \(Int(timeout))s")
        }
        let err = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            ? (res.stdout.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ? "kickstart exited \(res.status)" : res.stdout.trimmingCharacters(in: .whitespacesAndNewlines))
            : res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        return (false, "launchctl kickstart \(service): \(err)")
    }
}

public enum UserNotify {
    public static func send(title: String, message: String, runner: CommandRunner = BoundedProcess()) {
        let script = "on run argv\ndisplay notification (item 2 of argv) with title (item 1 of argv)\nend run"
        _ = runner.run("/usr/bin/osascript", ["-e", script, title, message], timeout: 5)
    }
}
