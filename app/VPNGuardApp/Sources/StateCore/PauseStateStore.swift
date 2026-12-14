import CoreRuntime
import Darwin
import Foundation
import VPNGuardSchema

/// Captive-portal pause state files (`pause_until`, `pause_token`, `pause_watcher.pid`).
/// Matches `src/vpnguard_core/pause_state.py` and `is_captive_pause_active` in `system.py` 1:1.
public enum PauseStateStore {
    public static func readPauseUntil(paths: VPNGuardPaths = .system, pauseFile: String? = nil) -> Int? {
        let target = pauseFile ?? paths.pauseUntilFile
        guard FileManager.default.fileExists(atPath: target),
              let raw = try? String(contentsOfFile: target, encoding: .utf8) else {
            return nil
        }
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let val = Int(cleaned), val > 0 else { return nil }
        return val
    }

    public static func isCaptivePauseActive(paths: VPNGuardPaths = .system, pauseFile: String? = nil) -> Bool {
        readPauseUntil(paths: paths, pauseFile: pauseFile) != nil
    }

    public static func readPauseToken(paths: VPNGuardPaths = .system, tokenFile: String? = nil) -> String? {
        let target = tokenFile ?? paths.pauseTokenFile
        guard FileManager.default.fileExists(atPath: target),
              let raw = try? String(contentsOfFile: target, encoding: .utf8) else {
            return nil
        }
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    public static func isPauseWatcherAlive(
        paths: VPNGuardPaths = .system,
        pidFile: String? = nil,
        runner: CommandRunner = BoundedProcess()
    ) -> pid_t? {
        let target = pidFile ?? paths.pauseWatcherPidFile
        guard FileManager.default.fileExists(atPath: target),
              let raw = try? String(contentsOfFile: target, encoding: .utf8),
              let pid = pid_t(raw.trimmingCharacters(in: .whitespacesAndNewlines)),
              pid > 0,
              pid != getpid() else {
            return nil
        }
        guard kill(pid, 0) == 0 else { return nil }
        let res = runner.run("/bin/ps", ["-p", String(pid), "-o", "command="], timeout: 3.0)
        if res.succeeded && res.stdout.contains("pause-watcher") {
            return pid
        }
        return nil
    }

    public static func clearPauseState(
        paths: VPNGuardPaths = .system,
        runDir: String? = nil,
        killWatcher: Bool = true,
        runner: CommandRunner = BoundedProcess()
    ) {
        let baseDir = runDir ?? paths.runDir
        let pauseFile = (baseDir as NSString).appendingPathComponent("pause_until")
        let tokenFile = (baseDir as NSString).appendingPathComponent("pause_token")
        let pidFile = (baseDir as NSString).appendingPathComponent("pause_watcher.pid")

        if killWatcher, let alivePid = isPauseWatcherAlive(paths: paths, pidFile: pidFile, runner: runner) {
            _ = kill(alivePid, SIGTERM)
        }

        let fm = FileManager.default
        for path in [pauseFile, tokenFile, pidFile] {
            if fm.fileExists(atPath: path) {
                try? fm.removeItem(atPath: path)
            }
        }
    }
}
