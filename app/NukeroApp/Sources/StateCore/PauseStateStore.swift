import CoreRuntime
import Darwin
import Foundation
import NukeroSchema

/// Captive-portal pause state files (`pause_until`, `pause_token`, `pause_watcher.pid`).
public enum PauseStateStore {
    public static func readPauseUntil(paths: NukeroPaths = .system, pauseFile: String? = nil) -> Int? {
        let target = pauseFile ?? paths.pauseUntilFile
        guard FileManager.default.fileExists(atPath: target),
              let raw = try? String(contentsOfFile: target, encoding: .utf8) else {
            return nil
        }
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let val = Int(cleaned), val > 0 else { return nil }
        return val
    }

    /// "A pause file with a positive timestamp exists" — expired values still count until
    /// `resume-if-expired` removes the files, which is what lifecycle/activation code relies on.
    /// Not the same as `isPauseInEffect`; do not use this one to ask "is protection paused right now".
    public static func isCaptivePauseActive(paths: NukeroPaths = .system, pauseFile: String? = nil) -> Bool {
        readPauseUntil(paths: paths, pauseFile: pauseFile) != nil
    }

    /// The single rule for "a captive pause is in effect now": the pause token exists, or `pause_until`
    /// holds a timestamp still in the future. Used by `nukero-netwatch` (failover gating) and by the CLI's
    /// `expect` check of automatic switches, so the two can never disagree.
    public static func isPauseInEffect(paths: NukeroPaths = .system, now: Date = Date()) -> Bool {
        if FileManager.default.fileExists(atPath: paths.pauseTokenFile) { return true }
        guard let raw = try? String(contentsOfFile: paths.pauseUntilFile, encoding: .utf8),
              let ts = TimeInterval(raw.trimmingCharacters(in: .whitespacesAndNewlines)) else { return false }
        return ts > now.timeIntervalSince1970
    }

    public static func readPauseToken(paths: NukeroPaths = .system, tokenFile: String? = nil) -> String? {
        let target = tokenFile ?? paths.pauseTokenFile
        guard FileManager.default.fileExists(atPath: target),
              let raw = try? String(contentsOfFile: target, encoding: .utf8) else {
            return nil
        }
        let cleaned = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        return cleaned.isEmpty ? nil : cleaned
    }

    public static func isPauseWatcherAlive(
        paths: NukeroPaths = .system,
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
        paths: NukeroPaths = .system,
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
