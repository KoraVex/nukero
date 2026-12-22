import Foundation
import Darwin

private final class ScriptPipeState: @unchecked Sendable {
    private let lock = NSLock()
    private let outHandle: FileHandle
    private let errHandle: FileHandle
    private let outFd: Int32
    private let errFd: Int32
    private var outData = Data()
    private var errData = Data()
    private var outClosed = false
    private var errClosed = false
    private var finished = false
    private let onOutput: (@Sendable (String) -> Void)?

    init(outPipe: Pipe, errPipe: Pipe, onOutput: (@Sendable (String) -> Void)? = nil) {
        self.outHandle = outPipe.fileHandleForReading
        self.errHandle = errPipe.fileHandleForReading
        self.outFd = outHandle.fileDescriptor
        self.errFd = errHandle.fileDescriptor
        self.onOutput = onOutput
        for fd in [outFd, errFd] {
            let fl = fcntl(fd, F_GETFL)
            if fl >= 0 {
                _ = fcntl(fd, F_SETFL, fl | O_NONBLOCK)
            }
        }
    }

    func startReading() {
        outHandle.readabilityHandler = { [weak self] fh in
            guard let self else {
                fh.readabilityHandler = nil
                return
            }
            if self.drainOut() {
                fh.readabilityHandler = nil
            }
        }
        errHandle.readabilityHandler = { [weak self] fh in
            guard let self else {
                fh.readabilityHandler = nil
                return
            }
            if self.drainErr() {
                fh.readabilityHandler = nil
            }
        }
    }

    private func drainOut() -> Bool {
        lock.lock()
        let prevCount = outData.count
        let eof = Self.drain(fd: outFd, into: &outData, closed: &outClosed, handle: outHandle)
        let snapshot: String? = (outData.count > prevCount && !finished && onOutput != nil)
            ? combinedSnapshotLocked()
            : nil
        lock.unlock()
        if let snapshot {
            onOutput?(snapshot)
        }
        return eof
    }

    private func drainErr() -> Bool {
        lock.lock()
        let prevCount = errData.count
        let eof = Self.drain(fd: errFd, into: &errData, closed: &errClosed, handle: errHandle)
        let snapshot: String? = (errData.count > prevCount && !finished && onOutput != nil)
            ? combinedSnapshotLocked()
            : nil
        lock.unlock()
        if let snapshot {
            onOutput?(snapshot)
        }
        return eof
    }

    private func combinedSnapshotLocked() -> String {
        let outStr = String(decoding: outData, as: UTF8.self)
        let errStr = String(decoding: errData, as: UTF8.self)
        return [outStr, errStr].filter { !$0.isEmpty }.joined(separator: "\n")
    }

    private static func drain(fd: Int32, into buf: inout Data, closed: inout Bool, handle: FileHandle) -> Bool {
        if closed { return true }
        var scratch = [UInt8](repeating: 0, count: 65_536)
        while true {
            let count = scratch.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return 0 }
                return Darwin.read(fd, base, raw.count)
            }
            if count > 0 {
                buf.append(scratch, count: count)
            } else if count == 0 {
                closed = true
                try? handle.close()
                return true
            } else {
                let err = errno
                if err == EINTR { continue }
                if err == EAGAIN || err == EWOULDBLOCK { return false }
                closed = true
                try? handle.close()
                return true
            }
        }
    }

    /// Atomically claims completion once, drains/closes pipes, and returns `(claimed, stdout, stderr)`.
    func claimCompletionAndClose() -> (claimed: Bool, out: Data, err: Data) {
        outHandle.readabilityHandler = nil
        errHandle.readabilityHandler = nil
        lock.lock()
        defer { lock.unlock() }
        if finished {
            return (false, Data(), Data())
        }
        finished = true
        _ = Self.drain(fd: outFd, into: &outData, closed: &outClosed, handle: outHandle)
        _ = Self.drain(fd: errFd, into: &errData, closed: &errClosed, handle: errHandle)
        if !outClosed {
            outClosed = true
            try? outHandle.close()
        }
        if !errClosed {
            errClosed = true
            try? errHandle.close()
        }
        return (true, outData, errData)
    }
}

public final class LocalRepoUpdater: @unchecked Sendable {
    public static let shared = LocalRepoUpdater()

    public static let defaultCheckTimeout: TimeInterval = 30.0
    /// A backstop against a hang, not a budget: it also covers a first build and the wait for Touch ID.
    /// Stopping the script earlier leaves a half-finished update behind.
    public static let defaultUpdateTimeout: TimeInterval = 1800.0
    static let updateLogPath = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Logs/Nukero/update.log")

    /// Keeps the output of the last local update, so a failure can be examined after the window closes.
    static func saveUpdateLog(_ text: String, path: String = updateLogPath) {
        let fm = FileManager.default
        try? fm.createDirectory(atPath: (path as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        let body = "\(ISO8601DateFormatter().string(from: Date()))\n\(SecretRedactor.redact(text))\n"
        _ = fm.createFile(atPath: path, contents: Data(body.utf8), attributes: [.posixPermissions: 0o600])
    }

    private let jsonDecoder = JSONDecoder()

    private init() {}

    public func checkForUpdates(
        repoPath: String,
        timeout: TimeInterval = LocalRepoUpdater.defaultCheckTimeout
    ) async throws -> UpdateCheckResult {
        let scriptPath = (repoPath as NSString).appendingPathComponent("update.sh")
        try ensureScriptAccessible(scriptPath)

        let output = try await runUserScript(
            executable: "/bin/bash",
            arguments: [scriptPath, "--check"],
            timeout: timeout
        )
        guard let data = output.data(using: .utf8) else {
            throw NukeroError.decodingError(L("Пустой ответ от update.sh --check"))
        }
        do {
            return try jsonDecoder.decode(UpdateCheckResult.self, from: data)
        } catch {
            throw NukeroError.decodingError(L("Ошибка разбора статуса обновления: %@", "\(error.localizedDescription)"))
        }
    }

    public func runUpdateScript(
        repoPath: String,
        forceApp: Bool = false,
        forceBackend: Bool = false,
        timeout: TimeInterval = LocalRepoUpdater.defaultUpdateTimeout,
        onOutput: (@Sendable (String) -> Void)? = nil
    ) async throws -> String {
        let scriptPath = (repoPath as NSString).appendingPathComponent("update.sh")
        try ensureScriptAccessible(scriptPath)

        let currentPid = ProcessInfo.processInfo.processIdentifier
        var args = [scriptPath, "--from-app-pid", "\(currentPid)"]
        if forceApp {
            args.append("--force-app")
        }
        if forceBackend {
            args.append("--force-backend")
        }
        return try await runUserScript(executable: "/bin/bash", arguments: args, timeout: timeout, onOutput: onOutput)
    }

    internal func runUserScript(
        executable: String,
        arguments: [String],
        timeout: TimeInterval,
        onOutput: (@Sendable (String) -> Void)? = nil
    ) async throws -> String {
        return try await withCheckedThrowingContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: executable)
            process.arguments = arguments
            var env = ProcessInfo.processInfo.environment
            env.removeValue(forKey: "NUKERO_THIRD_PARTY_DIR")
            env.removeValue(forKey: "NUKERO_BUILD_TOOLS_DIR")
            env["PATH"] = "/opt/homebrew/bin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
            process.environment = env
            process.standardInput = FileHandle.nullDevice

            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe

            let pipeState = ScriptPipeState(outPipe: outPipe, errPipe: errPipe, onOutput: onOutput)
            pipeState.startReading()

            let timeoutWork = DispatchWorkItem {
                let outcome = pipeState.claimCompletionAndClose()
                guard outcome.claimed else { return }

                process.terminationHandler = nil
                if process.isRunning {
                    let pid = process.processIdentifier
                    process.terminate()
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + 0.5) {
                        if kill(pid, 0) == 0 {
                            _ = kill(pid, SIGKILL)
                        }
                    }
                }

                let timeoutText = timeout >= 1.0 ? L("%@ сек", "\(Int(timeout))") : String(format: L("%.2f сек"), timeout)
                continuation.resume(
                    throwing: NukeroError.commandFailed(
                        L("Превышено время ожидания выполнения update.sh (%@). Процесс остановлен.", "\(timeoutText)")
                    )
                )
            }

            process.terminationHandler = { proc in
                timeoutWork.cancel()
                let outcome = pipeState.claimCompletionAndClose()
                guard outcome.claimed else { return }

                let outStr = String(decoding: outcome.out, as: UTF8.self)
                let errStr = String(decoding: outcome.err, as: UTF8.self)
                let combined = [outStr, errStr].filter { !$0.isEmpty }.joined(separator: "\n")

                if proc.terminationStatus == 0 {
                    continuation.resume(returning: outStr.isEmpty ? combined : outStr)
                } else if combined.localizedCaseInsensitiveContains("Operation not permitted") {
                    let scriptPath = arguments.first ?? ""
                    continuation.resume(throwing: NukeroError.commandFailed(Self.tccPermissionMessage(for: scriptPath)))
                } else {
                    continuation.resume(
                        throwing: NukeroError.commandFailed(
                            combined.isEmpty ? L("Ошибка выполнения скрипта (код %@)", "\(proc.terminationStatus)") : combined
                        )
                    )
                }
            }

            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + max(0.05, timeout), execute: timeoutWork)

            do {
                try process.run()
            } catch {
                timeoutWork.cancel()
                process.terminationHandler = nil
                let outcome = pipeState.claimCompletionAndClose()
                try? outPipe.fileHandleForWriting.close()
                try? errPipe.fileHandleForWriting.close()
                if outcome.claimed {
                    continuation.resume(throwing: NukeroError.commandFailed(error.localizedDescription))
                }
            }
        }
    }

    private func ensureScriptAccessible(_ scriptPath: String) throws {
        guard FileManager.default.fileExists(atPath: scriptPath) else {
            throw NukeroError.commandFailed(L("Скрипт обновления не найден по пути: %@", "\(scriptPath)"))
        }
        // Trigger native macOS TCC prompt directly from NukeroApp before spawning /bin/bash
        do {
            let handle = try FileHandle(forReadingFrom: URL(fileURLWithPath: scriptPath))
            _ = try? handle.read(upToCount: 1)
            try? handle.close()
        } catch let nsErr as NSError {
            if nsErr.domain == NSPOSIXErrorDomain && nsErr.code == Int(EPERM) ||
               nsErr.domain == NSCocoaErrorDomain && nsErr.code == NSFileReadNoPermissionError {
                throw NukeroError.commandFailed(Self.tccPermissionMessage(for: scriptPath))
            }
            throw NukeroError.commandFailed(L("Не удалось прочитать %@: %@", "\(scriptPath)", "\(nsErr.localizedDescription)"))
        }
        guard FileManager.default.isExecutableFile(atPath: scriptPath) else {
            throw NukeroError.commandFailed(L("Скрипт обновления не является исполняемым: %@", "\(scriptPath)"))
        }
    }

    private static func tccPermissionMessage(for scriptPath: String) -> String {
        return L(
            "Нет доступа macOS (TCC) к %@ (Operation not permitted).\nПричина: репозиторий находится в защищённой папке (Desktop), а при пересборке приложения с ad-hoc подписью macOS сбрасывает разрешение TCC.\nРешение:\n1) Выдайте доступ в «Системные настройки → Конфиденциальность и безопасность → Файлы и папки → Nukero» (или выполните: tccutil reset SystemPolicyDesktopFolder com.nukero.app),\n2) либо перенесите репозиторий в ~/Developer/nukero (не требует TCC), или запустите ./update.sh --no-pull из терминала.",
            scriptPath
        )
    }
}
