import AppKit
import Foundation
import Observation

/// Settings → Данные → «Удалить Nukero…»: runs the `uninstall.sh` bundled in
/// `Contents/Resources/backend/` as root behind the administrator prompt, then quits the app.
///
/// The script path travels as `argv` to `osascript` and is quoted by AppleScript's `quoted form of`,
/// never interpolated into AppleScript or shell source (same pattern as `GitHubReleaseUpdater`).
/// `--from-app` keeps the script from killing this app mid-run, so the outcome can be shown.
@MainActor
@Observable
public final class AppUninstaller {
    public enum Phase: Equatable {
        case idle
        case running
        case failed(String)
    }

    public private(set) var phase: Phase = .idle

    public init() {}

    public var isRunning: Bool { phase == .running }

    nonisolated static let scriptName = "uninstall.sh"
    nonisolated static let scriptSubdirectory = "backend"

    /// The bundled uninstaller, or `nil` for a build that lacks it.
    nonisolated static func bundledScriptURL(in bundle: Bundle = .main) -> URL? {
        guard let url = bundle.url(forResource: scriptName, withExtension: nil, subdirectory: scriptSubdirectory),
              FileManager.default.isReadableFile(atPath: url.path) else {
            return nil
        }
        return url
    }

    /// `osascript` arguments that run `/bin/bash <scriptPath> --from-app` as root.
    /// Output goes into the error text (`2>&1`), so a failure can name its last line.
    nonisolated static func osascriptArguments(scriptPath: String) -> [String] {
        let lines = [
            "on run argv",
            "do shell script \"cd / && /bin/bash \" & quoted form of (item 1 of argv) & \" --from-app 2>&1\" with administrator privileges",
            "end run"
        ]
        var args: [String] = []
        for line in lines { args += ["-e", line] }
        args += ["--", scriptPath]
        return args
    }

    nonisolated static func describeFailure(status: Int32, stderr: String) -> String {
        if stderr.contains("-128") || stderr.localizedCaseInsensitiveContains("User canceled") {
            return L("Удаление отменено — пароль администратора не введён. Ничего не изменилось.")
        }
        // The last lines carry the reason and, for groups macOS refused to delete, the commands to finish.
        let tail = VGFormatters.stripANSI(stderr)
            .split(separator: "\n")
            .map { $0.trimmingCharacters(in: .whitespaces) }
            .filter { !$0.isEmpty }
            .suffix(4)
        if !tail.isEmpty {
            return L("Не удалось удалить Nukero до конца: %@", tail.joined(separator: "\n"))
        }
        return L("Не удалось удалить Nukero (код %@).", "\(status)")
    }

    /// Runs the uninstaller and quits the app on success; on failure stays open with the reason.
    public func uninstall() async {
        guard phase != .running else { return }
        guard let script = Self.bundledScriptURL() else {
            phase = .failed(L("В этой сборке нет программы удаления. Запустите uninstall.sh из папки с исходным кодом Nukero."))
            return
        }
        phase = .running
        let args = Self.osascriptArguments(scriptPath: script.path)
        let result = await Task.detached(priority: .userInitiated) {
            Self.runOsascript(args)
        }.value
        if result.status == 0 {
            NSApp.terminate(nil)
            return
        }
        phase = .failed(Self.describeFailure(status: result.status, stderr: result.stderr))
    }

    public func reset() {
        if phase != .running { phase = .idle }
    }

    nonisolated private static func runOsascript(_ args: [String]) -> (status: Int32, stderr: String) {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = args
        proc.standardInput = FileHandle.nullDevice
        proc.standardOutput = FileHandle.nullDevice
        let errPipe = Pipe()
        proc.standardError = errPipe
        do {
            try proc.run()
            // Drain before waiting so a long error text never blocks on a full pipe.
            let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            return (proc.terminationStatus, String(decoding: errData, as: UTF8.self))
        } catch {
            return (-1, error.localizedDescription)
        }
    }
}
