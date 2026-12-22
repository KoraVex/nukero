import AppKit

/// Restarts the app in place (used after switching the interface language).
///
/// A detached shell waits for this process to exit and reopens the same bundle, so only one
/// instance ever runs. Protection is not touched: PF and the daemons run independently.
public enum AppRelauncher {
    static let dismissUpdateSheet = Notification.Name("com.nukero.dismissUpdateSheet")

    // SwiftUI dismissal is asynchronous. AppKit vetoes terminate while a sheet is attached.
    @MainActor
    static func prepareForUpdate(
        attempts: Int = 100,
        flush: @escaping @MainActor () async throws -> Void = { try await TrafficHistoryRecorder.shared.flush() },
        dismiss: @MainActor () -> Void = { NotificationCenter.default.post(name: dismissUpdateSheet, object: nil) },
        blocked: @MainActor () -> Bool = {
            NSApp.modalWindow != nil || NSApp.windows.contains { $0.attachedSheet != nil }
        }
    ) async -> Bool {
        let saved = await withCheckedContinuation { (reply: CheckedContinuation<Bool, Never>) in
            var finished = false
            let timeout = Task { @MainActor in
                do { try await Task.sleep(for: .seconds(5)) } catch { return }
                guard !finished else { return }
                finished = true
                reply.resume(returning: false)
            }
            Task { @MainActor in
                let success = (try? await flush()) != nil
                guard !finished else { return }
                finished = true
                timeout.cancel()
                reply.resume(returning: success)
            }
        }
        guard saved else { return false }
        dismiss()
        for _ in 0..<attempts {
            if !blocked() { return true }
            do { try await Task.sleep(for: .milliseconds(50)) } catch { return false }
        }
        return !blocked()
    }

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
