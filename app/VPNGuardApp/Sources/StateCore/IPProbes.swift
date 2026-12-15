import CoreRuntime
import Darwin
import Foundation
import VPNGuardSchema

/// Local TCP port checks and exit-IP probes (SOCKS5, HTTP proxy, physical interface).
public enum IPProbes {
    public static let curlBin = "/usr/bin/curl"

    /// Check if a TCP port is accepting connections on `host` using a non-blocking socket + `poll`.
    public static func checkPortListening(host: String, port: Int, timeout: TimeInterval = 0.5) -> Bool {
        guard (1...65535).contains(port) else { return false }

        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &res) == 0, let first = res else {
            return false
        }
        defer { freeaddrinfo(first) }

        let timeoutMs = Int32(max(50.0, timeout * 1000.0))
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let current = cursor {
            let sock = socket(current.pointee.ai_family, current.pointee.ai_socktype, current.pointee.ai_protocol)
            if sock >= 0 {
                var noSigPipe: Int32 = 1
                _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
                let flags = fcntl(sock, F_GETFL, 0)
                if flags >= 0 {
                    _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
                }

                let rc = connect(sock, current.pointee.ai_addr, current.pointee.ai_addrlen)
                if rc == 0 {
                    close(sock)
                    return true
                }
                if errno == EINPROGRESS {
                    var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
                    let ready = poll(&pfd, 1, timeoutMs)
                    if ready > 0 {
                        var soErr: Int32 = 0
                        var len = socklen_t(MemoryLayout<Int32>.size)
                        if getsockopt(sock, SOL_SOCKET, SO_ERROR, &soErr, &len) == 0 && soErr == 0 {
                            close(sock)
                            return true
                        }
                    }
                }
                close(sock)
            }
            cursor = current.pointee.ai_next
        }
        return false
    }

    /// Exit IP and location through the local SOCKS5 proxy.
    ///
    /// The mirrors run in parallel: through a long tunnel on a mobile uplink one cold HTTPS
    /// request often needs 2–4 s, and the old one-after-another walk either ran out of time or
    /// added the delays up. The answer is still deterministic: the highest-priority mirror that
    /// succeeds wins, decided as soon as every mirror above it has failed.
    public static func querySocks5IP(
        host: String,
        port: Int,
        timeout: TimeInterval = 2.5,
        runner: CommandRunner = BoundedProcess()
    ) -> [String: JSONValue]? {
        let proxy = "socks5h://\(host):\(port)"
        let mirrors: [(String, MirrorKind)] = [
            ("https://ipinfo.io/json", .ipinfo),
            ("https://api.ip.sb/geoip", .ipsb),
            ("https://ifconfig.co/json", .ifconfig),
        ]
        return firstMirrorAnswer(
            mirrors.map { (["-s", "--max-time", String(timeout), "-x", proxy, $0.0], $0.1) },
            timeout: timeout,
            runner: runner
        )
    }

    /// Exit IP and location through the local HTTP proxy (same parallel walk as SOCKS5).
    public static func queryHttpProxyIP(
        proxyURL: String,
        timeout: TimeInterval = 2.5,
        runner: CommandRunner = BoundedProcess()
    ) -> [String: JSONValue]? {
        let mirrors: [(String, MirrorKind)] = [
            ("https://ipinfo.io/json", .ipinfo),
            ("https://ifconfig.co/json", .ifconfig),
        ]
        return firstMirrorAnswer(
            mirrors.map { (["-s", "--max-time", String(timeout), "-x", proxyURL, $0.0], $0.1) },
            timeout: timeout,
            runner: runner
        )
    }

    enum MirrorKind { case ipinfo, ipsb, ifconfig }

    /// Runs every curl at once and returns the parsed answer of the highest-priority mirror that
    /// succeeded, without waiting for lower-priority ones once it is known.
    static func firstMirrorAnswer(
        _ requests: [(args: [String], kind: MirrorKind)],
        timeout: TimeInterval,
        runner: CommandRunner
    ) -> [String: JSONValue]? {
        guard !requests.isEmpty else { return nil }
        let procTimeout = max(5.0, timeout + 2.5)
        let lock = NSLock()
        var finished = [Bool](repeating: false, count: requests.count)
        var answers = [[String: JSONValue]?](repeating: nil, count: requests.count)
        let changed = DispatchSemaphore(value: 0)

        for (index, request) in requests.enumerated() {
            DispatchQueue.global(qos: .userInitiated).async {
                let res = runner.run(curlBin, request.args, timeout: procTimeout)
                let parsed = res.succeeded ? parseMirror(res.stdout, kind: request.kind) : nil
                lock.lock()
                answers[index] = parsed
                finished[index] = true
                lock.unlock()
                changed.signal()
            }
        }

        let deadline = DispatchTime.now() + procTimeout + 1.0
        while true {
            lock.lock()
            var decided: [String: JSONValue]?? = nil
            for index in requests.indices {
                if !finished[index] { break }
                if let answer = answers[index] {
                    decided = .some(answer)
                    break
                }
            }
            let allDone = !finished.contains(false)
            lock.unlock()
            if let decided { return decided }
            if allDone { return nil }
            if changed.wait(timeout: deadline) == .timedOut {
                // A runner that overstayed its own timeout: take the best answer already in.
                lock.lock(); defer { lock.unlock() }
                return answers.compactMap { $0 }.first
            }
        }
    }

    static func parseMirror(_ stdout: String, kind: MirrorKind) -> [String: JSONValue]? {
        let trimmed = stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let parsed = try? JSONValue.parse(string: trimmed),
              var data = parsed.objectValue,
              let ipVal = data["ip"]?.stringValue, !ipVal.isEmpty else {
            return nil
        }
        switch kind {
        case .ipsb:
            return [
                "ip": .string(ipVal),
                "country": .string(data["country_code"]?.stringValue ?? data["country"]?.stringValue ?? "Unknown"),
                "city": .string(data["city"]?.stringValue ?? ""),
                "org": .string(data["organization"]?.stringValue ?? data["isp"]?.stringValue ?? ""),
            ]
        case .ifconfig:
            return [
                "ip": .string(ipVal),
                "country": .string(data["country_iso"]?.stringValue ?? data["country"]?.stringValue ?? "Unknown"),
                "city": .string(data["city"]?.stringValue ?? ""),
                "org": .string(data["asn_org"]?.stringValue ?? ""),
            ]
        case .ipinfo:
            if let iso = data["country_iso"], data["country"] == nil {
                data["country"] = iso
            }
            return data
        }
    }

    public static func queryPhysicalIP(
        timeout: TimeInterval = 2.5,
        prober: BypassProbing? = nil,
        runner: CommandRunner = BoundedProcess()
    ) -> [String: JSONValue]? {
        let resolvedProber = prober ?? BypassProbeClient(runner: runner)
        let iface = resolvedProber.physicalDefaultInterface() ?? "en0"
        let procTimeout = max(5.0, timeout + 2.5)
        let res = runner.run(
            curlBin,
            ["-s", "--interface", iface, "--max-time", String(timeout), "https://ipinfo.io/json"],
            timeout: procTimeout
        )
        let trimmed = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard res.succeeded, !trimmed.isEmpty,
              let parsed = try? JSONValue.parse(string: trimmed),
              let data = parsed.objectValue else {
            return nil
        }
        return data
    }
}
