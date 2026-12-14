import Foundation

public final class BrowserLauncherService: @unchecked Sendable {
    public static let shared = BrowserLauncherService()

    public static let supportedChromiumCandidates: [String] = [
        "Google Chrome.app/Contents/MacOS/Google Chrome",
        "Google Chrome Canary.app/Contents/MacOS/Google Chrome Canary",
        "Brave Browser.app/Contents/MacOS/Brave Browser",
        "Microsoft Edge.app/Contents/MacOS/Microsoft Edge",
        "Chromium.app/Contents/MacOS/Chromium",
        "Ungoogled Chromium.app/Contents/MacOS/Chromium",
        "Vivaldi.app/Contents/MacOS/Vivaldi",
        "Arc.app/Contents/MacOS/Arc"
    ]

    private init() {}

    public func findSupportedChromiumBrowser() -> String? {
        let homeApps = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Applications").path
        let appDirs = ["/Applications", homeApps]
        for dir in appDirs {
            for rel in Self.supportedChromiumCandidates {
                let path = (dir as NSString).appendingPathComponent(rel)
                if FileManager.default.isExecutableFile(atPath: path) {
                    return path
                }
            }
        }
        return nil
    }

    public func launchProtectedBrowser() async throws {
        let browserPath = "/usr/local/bin/vpnguard-browser"
        guard FileManager.default.isExecutableFile(atPath: browserPath) else {
            throw VPNGuardError.commandFailed(L("Не найден %@. Выполните установку/обновление бэкенда.", "\(browserPath)"))
        }
        guard findSupportedChromiumBrowser() != nil else {
            throw VPNGuardError.commandFailed(L("Не найден Chromium-браузер (Chrome, Brave, Edge, Arc, Vivaldi или Chromium). Fallback на Safari запрещён для защиты от утечек."))
        }
        let logDir = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Logs/VPNGuard")
        try? FileManager.default.createDirectory(atPath: logDir, withIntermediateDirectories: true)
        let logPath = (logDir as NSString).appendingPathComponent("browser-launch.log")
        try await launchDetachedProcess(executablePath: browserPath, arguments: [], logPath: logPath)
    }

    private func launchDetachedProcess(executablePath: String, arguments: [String], logPath: String) async throws {
        FileManager.default.createFile(atPath: logPath, contents: nil, attributes: nil)
        guard let logHandle = FileHandle(forWritingAtPath: logPath) else {
            throw VPNGuardError.commandFailed(L("Не удалось открыть лог запуска %@", "\(logPath)"))
        }

        let process = Process()
        process.executableURL = URL(fileURLWithPath: executablePath)
        process.arguments = arguments
        process.standardInput = FileHandle.nullDevice
        process.standardOutput = logHandle
        process.standardError = logHandle

        final class OnceFlag: @unchecked Sendable {
            private let lock = NSLock()
            private var done = false
            func tryAcquire() -> Bool {
                lock.lock()
                defer { lock.unlock() }
                if done { return false }
                done = true
                return true
            }
        }

        let earlyExitStatus: Int32? = try await withCheckedThrowingContinuation { continuation in
            let once = OnceFlag()

            process.terminationHandler = { proc in
                guard once.tryAcquire() else { return }
                continuation.resume(returning: proc.terminationStatus)
            }

            do {
                try process.run()
            } catch {
                try? logHandle.close()
                if once.tryAcquire() {
                    continuation.resume(throwing: VPNGuardError.commandFailed(L("Ошибка запуска: %@", "\(error.localizedDescription)")))
                }
                return
            }

            // Close parent descriptor immediately so child never blocks on pipe buffers
            try? logHandle.close()

            // If child is still alive after 1.2s, consider launch healthy and detach
            DispatchQueue.global(qos: .userInitiated).asyncAfter(deadline: .now() + 1.2) {
                guard once.tryAcquire() else { return }
                continuation.resume(returning: nil)
            }
        }

        if let exitCode = earlyExitStatus, exitCode != 0 {
            let rawLog = (try? String(contentsOfFile: logPath, encoding: .utf8)) ?? ""
            let snippet = String(rawLog.trimmingCharacters(in: .whitespacesAndNewlines).prefix(300))
            throw VPNGuardError.commandFailed(snippet.isEmpty ? L("Процесс завершился с кодом %@", "\(exitCode)") : snippet)
        }
    }
}
