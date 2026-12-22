import Foundation
import Darwin

public struct CLIResult: Equatable, Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public init(exitCode: Int32, stdout: String, stderr: String) {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }

    public var isSuccess: Bool {
        return exitCode == 0
    }
}

private final class LockedPipeReader: @unchecked Sendable {
    private let handle: FileHandle
    private let fd: Int32
    private let lock = NSLock()
    private var buffer = Data()
    private var scratch = [UInt8](repeating: 0, count: 65_536)
    private var isClosed = false

    init(pipe: Pipe) {
        let fh = pipe.fileHandleForReading
        self.handle = fh
        self.fd = fh.fileDescriptor
        let flags = fcntl(self.fd, F_GETFL)
        if flags >= 0 {
            _ = fcntl(self.fd, F_SETFL, flags | O_NONBLOCK)
        }
    }

    func start() {
        handle.readabilityHandler = { [weak self] fh in
            guard let self else {
                fh.readabilityHandler = nil
                return
            }
            if self.readAvailableNonBlocking() {
                fh.readabilityHandler = nil
            }
        }
    }

    /// Reads all currently available bytes without blocking.
    /// Returns `true` when EOF or a fatal descriptor error is reached.
    @discardableResult
    private func readAvailableNonBlocking() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if isClosed {
            return true
        }
        while true {
            let count = scratch.withUnsafeMutableBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return 0 }
                return Darwin.read(fd, base, rawBuf.count)
            }
            if count > 0 {
                buffer.append(scratch, count: count)
            } else if count == 0 {
                isClosed = true
                try? handle.close()
                return true
            } else {
                let err = errno
                if err == EINTR {
                    continue
                }
                if err == EAGAIN || err == EWOULDBLOCK {
                    return false
                }
                isClosed = true
                try? handle.close()
                return true
            }
        }
    }

    func drainAndClose() -> Data {
        handle.readabilityHandler = nil
        _ = readAvailableNonBlocking()
        lock.lock()
        if !isClosed {
            isClosed = true
            try? handle.close()
        }
        let data = buffer
        lock.unlock()
        return data
    }

    func closeOnTimeout() -> Data {
        handle.readabilityHandler = nil
        lock.lock()
        if !isClosed {
            isClosed = true
            try? handle.close()
        }
        let data = buffer
        lock.unlock()
        return data
    }
}

private final class LockedPipeWriter: @unchecked Sendable {
    private let handle: FileHandle
    private let fd: Int32
    private let data: Data
    private let lock = NSLock()
    private var offset: Int = 0
    private var isClosed = false

    init(pipe: Pipe, data: Data) {
        let fh = pipe.fileHandleForWriting
        self.handle = fh
        self.fd = fh.fileDescriptor
        self.data = data
        let flags = fcntl(self.fd, F_GETFL)
        if flags >= 0 {
            _ = fcntl(self.fd, F_SETFL, flags | O_NONBLOCK)
        }
    }

    func start() {
        if data.isEmpty {
            close()
            return
        }
        handle.writeabilityHandler = { [weak self] fh in
            guard let self else {
                fh.writeabilityHandler = nil
                return
            }
            if self.writeAvailableNonBlocking() {
                fh.writeabilityHandler = nil
            }
        }
    }

    /// Writes as many bytes as the pipe accepts without blocking.
    /// Returns `true` when all bytes are written or the pipe closed.
    private func writeAvailableNonBlocking() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if isClosed {
            return true
        }
        while offset < data.count {
            let written = data.withUnsafeBytes { rawBuf -> Int in
                guard let base = rawBuf.baseAddress else { return 0 }
                let ptr = base.advanced(by: offset)
                return Darwin.write(fd, ptr, data.count - offset)
            }
            if written > 0 {
                offset += written
            } else if written < 0 {
                let err = errno
                if err == EINTR {
                    continue
                }
                if err == EAGAIN || err == EWOULDBLOCK {
                    return false
                }
                isClosed = true
                try? handle.close()
                return true
            } else {
                break
            }
        }
        if offset >= data.count {
            isClosed = true
            try? handle.close()
            return true
        }
        return false
    }

    func close() {
        handle.writeabilityHandler = nil
        lock.lock()
        if !isClosed {
            isClosed = true
            try? handle.close()
        }
        lock.unlock()
    }
}

public final class CLIExecutor: PrivilegedBackendTransport, @unchecked Sendable {
    public static let shared = CLIExecutor()
    public var transportKind: PrivilegedBackendTransportKind { .sudoCLI }

    private let executablePath: String
    private let argumentsPrefix: [String]

    private convenience init() {
        self.init(
            executablePath: "/usr/bin/sudo",
            argumentsPrefix: ["-n", "/usr/local/bin/nukero"]
        )
    }

    internal init(executablePath: String, argumentsPrefix: [String]) {
        self.executablePath = executablePath
        self.argumentsPrefix = argumentsPrefix
        signal(SIGPIPE, SIG_IGN)
    }

    public func execute(
        arguments: [String],
        stdinData: Data? = nil,
        timeout: TimeInterval = 25.0
    ) async -> CLIResult {
        let execPath = self.executablePath
        let prefix = self.argumentsPrefix

        return await withCheckedContinuation { continuation in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: execPath)
            process.arguments = prefix + arguments

            let outPipe = Pipe()
            let errPipe = Pipe()
            process.standardOutput = outPipe
            process.standardError = errPipe

            let outReader = LockedPipeReader(pipe: outPipe)
            let errReader = LockedPipeReader(pipe: errPipe)

            let (inPipe, inWriter): (Pipe?, LockedPipeWriter?)
            if let dataToWrite = stdinData {
                let pipe = Pipe()
                process.standardInput = pipe
                inPipe = pipe
                inWriter = LockedPipeWriter(pipe: pipe, data: dataToWrite)
            } else {
                process.standardInput = FileHandle.nullDevice
                inPipe = nil
                inWriter = nil
            }

            let stateLock = NSLock()
            var finished = false

            let finishOnce: (Int32, String, String) -> Void = { code, outStr, errStr in
                stateLock.lock()
                if finished {
                    stateLock.unlock()
                    return
                }
                finished = true
                stateLock.unlock()
                continuation.resume(returning: CLIResult(exitCode: code, stdout: outStr, stderr: errStr))
            }

            let timeoutWork = DispatchWorkItem {
                stateLock.lock()
                let alreadyFinished = finished
                stateLock.unlock()
                guard !alreadyFinished else { return }

                // Detach handlers and close pipe FDs immediately so hung setuid sudo cannot leak FDs or GCD threads.
                inWriter?.close()
                let partialOutData = outReader.closeOnTimeout()
                let partialErrData = errReader.closeOnTimeout()
                process.terminationHandler = nil

                if process.isRunning {
                    process.terminate()
                }

                let partialOut = String(decoding: partialOutData, as: UTF8.self)
                let partialErr = String(decoding: partialErrData, as: UTF8.self)
                let timeoutDisplay = timeout >= 1.0
                    ? L("%@с", "\(Int(timeout))")
                    : String(format: L("%.2fс"), timeout)
                let errMsg = partialErr.isEmpty ? L("Команда превысила таймаут (%@)", "\(timeoutDisplay)") : partialErr
                finishOnce(-2, partialOut, errMsg)
            }

            process.terminationHandler = { proc in
                timeoutWork.cancel()
                inWriter?.close()
                let outData = outReader.drainAndClose()
                let errData = errReader.drainAndClose()
                let outStr = String(decoding: outData, as: UTF8.self)
                let errStr = String(decoding: errData, as: UTF8.self)
                finishOnce(proc.terminationStatus, outStr, errStr)
            }

            outReader.start()
            errReader.start()
            DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + timeout, execute: timeoutWork)

            do {
                try process.run()
                inWriter?.start()
            } catch {
                timeoutWork.cancel()
                process.terminationHandler = nil
                inWriter?.close()
                _ = outReader.closeOnTimeout()
                _ = errReader.closeOnTimeout()
                try? outPipe.fileHandleForWriting.close()
                try? errPipe.fileHandleForWriting.close()
                if let pipe = inPipe {
                    try? pipe.fileHandleForReading.close()
                }
                finishOnce(-1, "", error.localizedDescription)
            }
        }
    }
}
