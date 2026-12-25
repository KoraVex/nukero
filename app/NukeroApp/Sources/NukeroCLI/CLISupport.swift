import CoreRuntime
import Darwin
import Foundation
import LifecycleCore
import NukeroSchema
import ServerCore

enum CLIError: Error, CustomStringConvertible {
    case unknownCommand(String)
    case usage(String)

    var description: String {
        switch self {
        case .unknownCommand(let cmd):
            return "Unknown command: \(cmd)"
        case .usage(let msg):
            return msg
        }
    }
}

func appendRedactedCrashLog(_ message: String, paths: NukeroPaths = .system) {
    let redacted = SecretRedactor.redact(message)
    let ts = ISO8601DateFormatter().string(from: Date())
    let line = "[\(ts)] \(redacted)\n"
    guard geteuid() == 0 else { return }
    LogRotation.rotateDaemonLogIfNeeded(path: paths.logCliPath)
    let fd = open(paths.logCliPath, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return }
    _ = fchmod(fd, 0o600)
    let data = Data(line.utf8)
    data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        var offset = 0
        while offset < raw.count {
            let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            offset += n
        }
    }
    close(fd)
}

func writeStderr(_ text: String) {
    let data = Data((text + "\n").utf8)
    data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        var offset = 0
        while offset < raw.count {
            let n = Darwin.write(STDERR_FILENO, base.advanced(by: offset), raw.count - offset)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            offset += n
        }
    }
}

func printJSON(_ value: JSONValue, pretty: Bool = true) throws {
    let data = try value.encodeData(pretty: pretty, sortedKeys: false)
    let text = String(decoding: data, as: UTF8.self)
    print(text)
}

func writeJSONError(_ message: String) {
    let safe = SecretRedactor.redact(message)
    let errVal: JSONValue = .object([
        "status": .string("error"),
        "message": .string(safe),
    ])
    if let data = try? errVal.encodeData(pretty: false, sortedKeys: false) {
        writeStderr(String(decoding: data, as: UTF8.self))
    } else {
        writeStderr("{\"status\": \"error\", \"message\": \"internal error\"}")
    }
}

func emitServerOutcome(_ out: ServerCommands.CommandOutput, pretty: Bool = true) throws -> Int32 {
    if out.isError {
        if let data = try? out.payload.encodeData(pretty: pretty, sortedKeys: false) {
            writeStderr(String(decoding: data, as: UTF8.self))
        } else {
            writeStderr("{\"status\": \"error\", \"message\": \"internal error\"}")
        }
        return out.exitCode
    }
    try printJSON(out.payload, pretty: pretty)
    return out.exitCode
}

func emitLifecycleOutcome(_ out: LifecycleOutput) -> Int32 {
    if !out.stdout.isEmpty {
        print(out.stdout)
    }
    if !out.stderr.isEmpty {
        writeStderr(out.stderr)
    }
    return out.exitCode
}
