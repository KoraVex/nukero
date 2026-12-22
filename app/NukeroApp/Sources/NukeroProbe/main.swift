import BypassProbeCore
import CoreRuntime
import Darwin
import Foundation
import NukeroSchema

/// Unprivileged bypass probe worker (`/usr/local/libexec/nukero-probe`).
///
/// Spawned in production by the pure-C `nukero-gid890-exec` trampoline after dropping
/// credentials to GID 890 + UID `nobody`. Reads one JSON request from stdin and writes one
/// JSON response line to stdout.
signal(SIGPIPE, SIG_IGN)

// Raise soft RLIMIT_NOFILE so concurrent Xray URL-test batches never hit EMFILE.
do {
    var rl = rlimit()
    if getrlimit(RLIMIT_NOFILE, &rl) == 0 {
        let target: rlim_t = 4096
        let desired = min(target, rl.rlim_max)
        if rl.rlim_cur < desired {
            rl.rlim_cur = desired
            _ = setrlimit(RLIMIT_NOFILE, &rl)
        }
    }
}

private func emitJSON(_ value: JSONValue) {
    if let data = try? value.encodeData(pretty: false, sortedKeys: true) {
        var line = data
        line.append(0x0A)
        line.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(STDOUT_FILENO, base.advanced(by: offset), raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if n == 0 { break }
                offset += n
            }
        }
    }
}

do {
    let requestText = try BoundedStdin.read()
    let response = ProbeWorker.execute(requestJSON: requestText)
    emitJSON(response)
    exit(response["ok"]?.boolValue == true ? 0 : 1)
} catch {
    let safe = SecretRedactor.redact("\(error)")
    emitJSON(.object([
        "ok": .bool(false),
        "error": .string(safe),
    ]))
    exit(1)
}
