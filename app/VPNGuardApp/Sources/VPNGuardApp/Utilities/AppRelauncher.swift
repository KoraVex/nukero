import AppKit

/// Restarts the app in place (used after switching the interface language).
///
/// A detached shell waits for this process to exit and reopens the same bundle, so only one
/// instance ever runs. Protection is not touched: PF and the daemons run independently.
public enum AppRelauncher {
    public static func relaunch() {
        let bundlePath = Bundle.main.bundlePath
        guard bundlePath.hasSuffix(".app") else {
            NSApp.terminate(nil)
            return
        }
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/bin/sh")
        // $0 = PID to wait for, $1 = bundle to reopen (passed as arguments, never interpolated into the script).
        proc.arguments = [
            "-c",
            "for _ in $(seq 1 100); do kill -0 \"$0\" 2>/dev/null || break; sleep 0.1; done; exec /usr/bin/open \"$1\"",
            String(ProcessInfo.processInfo.processIdentifier),
            bundlePath,
        ]
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        proc.standardError = FileHandle.nullDevice
        do {
            try proc.run()
        } catch {
            return
        }
        NSApp.terminate(nil)
    }
}
