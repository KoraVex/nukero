import CoreRuntime
import Darwin
import Foundation
import SysNetCore
import NukeroSchema

/// Bounded reverse-tail log reader, sensitive literal collector, and `nukero logs --json` builder.
public enum LogTailer {
    private static let safeIPs: Set<String> = [
        "127.0.0.1", "0.0.0.0", "1.1.1.1", "77.88.8.8", "172.19.0.1", "172.19.0.2",
    ]

    private static let ipv4Regex = try? NSRegularExpression(pattern: #"\b(?:\d{1,3}\.){3}\d{1,3}\b"#)

    /// Read the last `maxLines` lines from a log file by seeking backwards in binary 8 KiB chunks.
    /// Splits on raw `0x0A` (and strips trailing `0x0D`) BEFORE UTF-8 decoding so chunk boundaries
    /// never split multibyte UTF-8 sequences.
    public static func tailFileLines(path: String, maxLines: Int = 150) -> String {
        guard FileManager.default.fileExists(atPath: path) else {
            return "(Файл не найден: \(path))"
        }
        guard maxLines > 0 else {
            return "(Лог пуст)"
        }

        let fd = open(path, O_RDONLY | O_CLOEXEC | O_NOFOLLOW | O_NONBLOCK)
        guard fd >= 0 else {
            return "(Ошибка чтения \(path): errno \(errno))"
        }
        defer { close(fd) }

        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            return "(Недопустимый файл журнала)"
        }
        let fileSize = lseek(fd, 0, SEEK_END)
        guard fileSize >= 0 else {
            return "(Ошибка чтения \(path): errno \(errno))"
        }
        if fileSize == 0 {
            return "(Лог пуст)"
        }

        let chunkSize: off_t = 8192
        var pos = fileSize
        var chunks: [Data] = []
        var newlineCount = 0

        // Bound memory even if a daemon prints a single unterminated line.
        let byteBudget: off_t = 512 * 1024
        while pos > 0 && newlineCount <= maxLines && fileSize - pos < byteBudget {
            let readSize = Int(min(chunkSize, pos))
            pos -= off_t(readSize)
            if lseek(fd, pos, SEEK_SET) < 0 {
                return "(Ошибка чтения \(path): errno \(errno))"
            }
            var buf = [UInt8](repeating: 0, count: readSize)
            var totalRead = 0
            while totalRead < readSize {
                let n = buf.withUnsafeMutableBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return -1 }
                    return Darwin.read(fd, base.advanced(by: totalRead), readSize - totalRead)
                }
                if n > 0 {
                    totalRead += n
                } else if n == 0 {
                    break
                } else {
                    if errno == EINTR { continue }
                    return "(Ошибка чтения \(path): errno \(errno))"
                }
            }
            let chunk = Data(buf[0..<totalRead])
            for byte in chunk where byte == 0x0A {
                newlineCount += 1
            }
            chunks.append(chunk)
        }

        // Assemble in forward order in raw bytes
        var tailBytes = Data()
        for chunk in chunks.reversed() {
            tailBytes.append(chunk)
        }
        if pos > 0 {
            // Never return a partial line that may have lost its redaction prefix.
            guard let end = tailBytes.firstIndex(of: 0x0A) else {
                return "(Слишком длинная строка журнала)"
            }
            tailBytes = Data(tailBytes.dropFirst(end + 1))
        }

        // Split lines on raw byte ranges (\n, \r\n, \r) without copying each line via `subdata(in:)`.
        var lineRanges: [Range<Int>] = []
        var lineStart = 0
        let count = tailBytes.count
        var i = 0
        while i < count {
            let b = tailBytes[i]
            if b == 0x0A {
                lineRanges.append(lineStart..<i)
                i += 1
                lineStart = i
            } else if b == 0x0D {
                lineRanges.append(lineStart..<i)
                if i + 1 < count && tailBytes[i + 1] == 0x0A {
                    i += 2
                } else {
                    i += 1
                }
                lineStart = i
            } else {
                i += 1
            }
        }
        if lineStart < count {
            lineRanges.append(lineStart..<count)
        }

        let sliced = lineRanges.count > maxLines ? lineRanges.suffix(maxLines) : lineRanges[...]
        var joined = Data()
        joined.reserveCapacity(count)
        for (idx, range) in sliced.enumerated() {
            if idx > 0 { joined.append(0x0A) }
            joined.append(tailBytes[range])
        }
        let text = String(decoding: joined, as: UTF8.self).trimmingCharacters(in: .whitespacesAndNewlines)
        return text.isEmpty ? "(Лог пуст)" : text
    }

    /// Collect configured server IPs/hosts/SNI/keys and Clash API secret for log redaction.
    public static func collectSensitiveLiterals(paths: NukeroPaths = .system) -> [String] {
        var literals: [String] = []
        var seen = Set<String>()

        func addLit(_ val: String?) {
            guard let val else { return }
            let s = val.trimmingCharacters(in: .whitespacesAndNewlines)
            guard s.count >= 4, !safeIPs.contains(s), !s.hasPrefix("127.0.0.") else { return }
            if seen.insert(s).inserted {
                literals.append(s)
            }
        }

        if let secret = try? String(contentsOfFile: paths.apiSecretPath, encoding: .utf8) {
            addLit(secret)
        }

        if let data = FileManager.default.contents(atPath: paths.serversFilePath),
           let parsed = try? JSONValue.parse(data: data),
           let servers = parsed["servers"]?.arrayValue {
            for s in servers {
                addLit(s["host"]?.stringValue)
                addLit(s["sni"]?.stringValue)
                if let resolved = s["resolvedIps"]?.arrayValue {
                    for ip in resolved { addLit(ip.stringValue) }
                }
                if let outbounds = s["xrayConfig"]?["outbounds"]?.arrayValue {
                    for out in outbounds {
                        let stream = out["streamSettings"]
                        let rs = stream?["realitySettings"]
                        addLit(rs?["publicKey"]?.stringValue)
                        addLit(rs?["shortId"]?.stringValue)
                        addLit(rs?["serverName"]?.stringValue)
                        let ts = stream?["tlsSettings"]
                        addLit(ts?["serverName"]?.stringValue)
                        let settings = out["settings"]
                        if let srvEntries = settings?["servers"]?.arrayValue {
                            for entry in srvEntries {
                                addLit(entry["password"]?.stringValue)
                                addLit(entry["secret"]?.stringValue)
                            }
                        }
                        if let vnextEntries = settings?["vnext"]?.arrayValue {
                            for vnext in vnextEntries {
                                if let users = vnext["users"]?.arrayValue {
                                    for u in users {
                                        addLit(u["password"]?.stringValue)
                                    }
                                }
                            }
                        }
                    }
                }
                if let awg = s["awgConfig"]?.objectValue {
                    addLit(awg["interface"]?["privateKey"]?.stringValue)
                    let peer = awg["peer"]
                    addLit(peer?["publicKey"]?.stringValue)
                    addLit(peer?["presharedKey"]?.stringValue)
                    let obf = awg["obfuscation"]
                    addLit(obf?["headerProtectionKey"]?.stringValue)
                    for key in ["i1", "i2", "i3", "i4", "i5"] {
                        addLit(obf?[key]?.stringValue)
                    }
                }
            }
        }

        if let egressText = try? String(contentsOfFile: paths.pfEgressFile, encoding: .utf8),
           let regex = ipv4Regex {
            let ns = egressText as NSString
            for match in regex.matches(in: egressText, range: NSRange(location: 0, length: ns.length)) {
                addLit(ns.substring(with: match.range))
            }
        }

        // Replace longest literals first to avoid partial prefix masking
        literals.sort { $0.count > $1.count }
        return literals
    }

    /// Execute a read-only diagnostic command and return bounded stdout/stderr.
    public static func runDiagCmd(
        _ executable: String,
        _ args: [String],
        maxLines: Int = 120,
        runner: CommandRunner = BoundedProcess()
    ) -> String {
        let res = runner.run(executable, args, timeout: 5.0)
        let stdoutTrimmed = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        let stderrTrimmed = res.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = !stdoutTrimmed.isEmpty ? stdoutTrimmed : (!stderrTrimmed.isEmpty ? stderrTrimmed : "(пусто)")
        let lines = raw.components(separatedBy: .newlines).prefix(maxLines)
        return lines.joined(separator: "\n")
    }

    /// Build the full sanitized `nukero logs --json` report.
    public static func buildLogsReport(
        paths: NukeroPaths = .system,
        runner: CommandRunner = BoundedProcess(),
        now: Date = Date()
    ) -> JSONValue {
        let compiledSecrets = SecretRedactor.CompiledSecrets(extraSecrets: collectSensitiveLiterals(paths: paths))

        let singboxLog: String
        let xrayLog: String
        let pfLog: String
        let netwatchLog: String
        let awgLog: String
        let pfMain: String
        let pfEgress: String
        let dnsOut: String
        let utunOut: String
        if runner is BoundedProcess {
            let group = DispatchGroup()
            let queue = DispatchQueue.global(qos: .userInitiated)
            var _singbox = ""
            var _xray = ""
            var _pf = ""
            var _netwatch = ""
            var _awg = ""
            var _pfMain = ""
            var _pfEgress = ""
            var _dnsOut = ""
            var _utunOut = ""
            group.enter(); queue.async { _singbox = SecretRedactor.redact(tailFileLines(path: paths.logSingboxPath, maxLines: 150), compiled: compiledSecrets); group.leave() }
            group.enter(); queue.async { _xray = SecretRedactor.redact(tailFileLines(path: paths.logXrayPath, maxLines: 150), compiled: compiledSecrets); group.leave() }
            group.enter(); queue.async { _pf = SecretRedactor.redact(tailFileLines(path: paths.logPfPath, maxLines: 150), compiled: compiledSecrets); group.leave() }
            group.enter(); queue.async { _netwatch = SecretRedactor.redact(tailFileLines(path: paths.logNetwatchPath, maxLines: 150), compiled: compiledSecrets); group.leave() }
            group.enter(); queue.async { _awg = SecretRedactor.redact(tailFileLines(path: paths.logAwgPath, maxLines: 150), compiled: compiledSecrets); group.leave() }
            group.enter(); queue.async { _pfMain = runDiagCmd(PFControl.pfctl, ["-a", "nukero", "-s", "rules"], maxLines: 120, runner: runner); group.leave() }
            group.enter(); queue.async { _pfEgress = runDiagCmd(PFControl.pfctl, ["-a", "nukero/egress", "-s", "rules"], maxLines: 60, runner: runner); group.leave() }
            group.enter(); queue.async { _dnsOut = runDiagCmd("/usr/sbin/scutil", ["--dns"], maxLines: 120, runner: runner); group.leave() }
            group.enter(); queue.async { _utunOut = runDiagCmd(PFControl.ifconfig, ["utun99"], maxLines: 60, runner: runner); group.leave() }
            group.wait()
            singboxLog = _singbox
            xrayLog = _xray
            pfLog = _pf
            netwatchLog = _netwatch
            awgLog = _awg
            pfMain = _pfMain
            pfEgress = _pfEgress
            dnsOut = _dnsOut
            utunOut = _utunOut
        } else {
            singboxLog = SecretRedactor.redact(tailFileLines(path: paths.logSingboxPath, maxLines: 150), compiled: compiledSecrets)
            xrayLog = SecretRedactor.redact(tailFileLines(path: paths.logXrayPath, maxLines: 150), compiled: compiledSecrets)
            pfLog = SecretRedactor.redact(tailFileLines(path: paths.logPfPath, maxLines: 150), compiled: compiledSecrets)
            netwatchLog = SecretRedactor.redact(tailFileLines(path: paths.logNetwatchPath, maxLines: 150), compiled: compiledSecrets)
            awgLog = SecretRedactor.redact(tailFileLines(path: paths.logAwgPath, maxLines: 150), compiled: compiledSecrets)
            pfMain = runDiagCmd(PFControl.pfctl, ["-a", "nukero", "-s", "rules"], maxLines: 120, runner: runner)
            pfEgress = runDiagCmd(PFControl.pfctl, ["-a", "nukero/egress", "-s", "rules"], maxLines: 60, runner: runner)
            dnsOut = runDiagCmd("/usr/sbin/scutil", ["--dns"], maxLines: 120, runner: runner)
            utunOut = runDiagCmd(PFControl.ifconfig, ["utun99"], maxLines: 60, runner: runner)
        }
        let logsPayload: JSONValue = .object([
            "singbox": .string(singboxLog),
            "xray": .string(xrayLog),
            "pf": .string(pfLog),
            "netwatch": .string(netwatchLog),
            "awg": .string(awgLog),
        ])
        let pfCombined = "# anchor nukero\n\(pfMain)\n\n# sub-anchor nukero/egress\n\(pfEgress)"

        let systemPayload: JSONValue = .object([
            "pfRules": .string(SecretRedactor.redact(pfCombined, compiled: compiledSecrets)),
            "dns": .string(SecretRedactor.redact(dnsOut, compiled: compiledSecrets)),
            "utun": .string(SecretRedactor.redact(utunOut, compiled: compiledSecrets)),
        ])

        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime]
        formatter.timeZone = TimeZone(secondsFromGMT: 0)

        return .object([
            "generatedAt": .string(formatter.string(from: now)),
            "logs": logsPayload,
            "system": systemPayload,
        ])
    }
}
