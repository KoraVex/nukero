import CoreRuntime
import Darwin
import Foundation
import NukeroSchema

/// Lightweight native probes invoked inside `nukero-exec` (GID 888) or outside Nukero GIDs
/// (`sudo -u nobody`) during `nukero test`. Replaces inline `python3 -c` snippets so the
/// 16-point audit has zero Python runtime dependency.
public enum AuditProbe {
    private static let ipv4Regex = try? NSRegularExpression(pattern: #"\b(?:\d{1,3}\.){3}\d{1,3}\b"#)

    /// Minimal DNS A query for `google.com`.
    private static let dnsQueryBytes: [UInt8] = [
        0x00, 0x01, 0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        0x06, 0x67, 0x6f, 0x6f, 0x67, 0x6c, 0x65, 0x03, 0x63, 0x6f, 0x6d, 0x00,
        0x00, 0x01, 0x00, 0x01,
    ]

    /// What a direct probe actually learned. "Not sent" and "no route" are never evidence that PF blocked anything.
    public enum Outcome: String, Sendable {
        case reached
        /// The packet left (or the kernel/PF refused it) and nothing answered: refused, reset, EPERM or timeout.
        case noReply = "noreply"
        /// The probe could not be sent at all (bad argument, socket/resolve failure).
        case notSent = "notsent"
        /// No route / address to reach the destination (e.g. no IPv6 uplink): not attributable to PF.
        case noRoute = "noroute"

        fileprivate var rank: Int {
            switch self {
            case .reached: return 3
            case .noReply: return 2
            case .noRoute: return 1
            case .notSent: return 0
            }
        }

        public var exitCode: Int32 {
            switch self {
            case .reached: return 0
            case .noReply: return 1
            case .notSent: return 3
            case .noRoute: return 4
            }
        }
    }

    /// Combine several attempts of one logical probe: any success wins, any unsent attempt taints "blocked".
    public static func combine(_ outcomes: [Outcome]) -> Outcome {
        if outcomes.contains(.reached) { return .reached }
        if outcomes.isEmpty { return .notSent }
        if outcomes.allSatisfy({ $0 == .noReply }) { return .noReply }
        if outcomes.contains(.notSent) { return .notSent }
        if outcomes.contains(.noRoute) { return .noRoute }
        return .notSent
    }

    private static func classify(errno code: Int32) -> Outcome {
        switch code {
        case EPERM, EACCES, ECONNREFUSED, ECONNRESET, ETIMEDOUT, ECONNABORTED:
            return .noReply
        case ENETUNREACH, EHOSTUNREACH, EADDRNOTAVAIL, ENETDOWN, EHOSTDOWN:
            return .noRoute
        default:
            return .notSent
        }
    }

    /// Attempt a direct TCP connect to `host:port` (IPv4 or IPv6) within `timeoutMs`.
    public static func tcpProbe(host: String, port: Int, timeoutMs: Int32 = 1500) -> Outcome {
        guard (1...65535).contains(port) else { return .notSent }
        var hints = addrinfo()
        hints.ai_family = AF_UNSPEC
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(port), &hints, &res) == 0, let first = res else {
            return .notSent
        }
        defer { freeaddrinfo(first) }

        let clampedMs = max(Int32(50), timeoutMs)
        var outcomes: [Outcome] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let current = cursor {
            cursor = current.pointee.ai_next
            let sock = socket(current.pointee.ai_family, current.pointee.ai_socktype, current.pointee.ai_protocol)
            guard sock >= 0 else {
                outcomes.append(.notSent)
                continue
            }
            var noSigPipe: Int32 = 1
            _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
            let flags = fcntl(sock, F_GETFL, 0)
            if flags >= 0 {
                _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
            }
            let rc = connect(sock, current.pointee.ai_addr, current.pointee.ai_addrlen)
            if rc == 0 {
                close(sock)
                return .reached
            }
            if errno == EINPROGRESS {
                var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
                if poll(&pfd, 1, clampedMs) > 0 {
                    var soErr: Int32 = 0
                    var len = socklen_t(MemoryLayout<Int32>.size)
                    if getsockopt(sock, SOL_SOCKET, SO_ERROR, &soErr, &len) == 0 {
                        outcomes.append(soErr == 0 ? .reached : classify(errno: soErr))
                        if soErr == 0 {
                            close(sock)
                            return .reached
                        }
                    } else {
                        outcomes.append(.notSent)
                    }
                } else {
                    outcomes.append(.noReply) // sent, nothing came back within the timeout
                }
            } else {
                outcomes.append(classify(errno: errno))
            }
            close(sock)
        }
        return combine(outcomes)
    }

    public static func tcpConnect(host: String, port: Int, timeoutMs: Int32 = 1500) -> Bool {
        tcpProbe(host: host, port: port, timeoutMs: timeoutMs) == .reached
    }

    /// Attempt a direct UDP DNS query to `ip:port` and wait for any reply within `timeoutMs`.
    public static func udpDNSProbe(ip: String, port: Int = 53, timeoutMs: Int32 = 1000) -> Outcome {
        guard (1...65535).contains(port) else { return .notSent }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        guard inet_pton(AF_INET, ip, &addr.sin_addr) == 1 else { return .notSent }

        let sock = socket(AF_INET, SOCK_DGRAM, 0)
        guard sock >= 0 else { return .notSent }
        defer { close(sock) }

        var noSigPipe: Int32 = 1
        _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))

        let sent = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { saPtr in
                dnsQueryBytes.withUnsafeBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return -1 }
                    return sendto(sock, base, raw.count, 0, saPtr, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent > 0 else { return classify(errno: errno) }

        var pfd = pollfd(fd: sock, events: Int16(POLLIN), revents: 0)
        guard poll(&pfd, 1, max(Int32(50), timeoutMs)) > 0 else { return .noReply }

        var buf = [UInt8](repeating: 0, count: 512)
        let n = buf.withUnsafeMutableBytes { raw -> Int in
            guard let base = raw.baseAddress else { return -1 }
            return recv(sock, base, raw.count, 0)
        }
        return n > 0 ? .reached : .noReply
    }

    public static func udpDNSQuery(ip: String, port: Int = 53, timeoutMs: Int32 = 1000) -> Bool {
        udpDNSProbe(ip: ip, port: port, timeoutMs: timeoutMs) == .reached
    }

    /// Snapshot sandbox proxy/browser/TZ environment variables as JSON (for Check 10).
    public static func sandboxEnvJSON(env: [String: String] = ProcessInfo.processInfo.environment) -> String {
        func val(_ key: String) -> JSONValue {
            env[key].map(JSONValue.string) ?? .null
        }
        let obj: JSONValue = .object([
            "HTTP_PROXY": val("HTTP_PROXY"),
            "http_proxy": val("http_proxy"),
            "HTTPS_PROXY": val("HTTPS_PROXY"),
            "https_proxy": val("https_proxy"),
            "ALL_PROXY": val("ALL_PROXY"),
            "all_proxy": val("all_proxy"),
            "NO_PROXY": val("NO_PROXY"),
            "BROWSER": val("BROWSER"),
            "CLAUDE": val("CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC"),
            "TZ": val("TZ"),
        ])
        if let data = try? obj.encodeData(pretty: false, sortedKeys: false) {
            return String(decoding: data, as: UTF8.self)
        }
        return "{}"
    }

    /// Query foreign (`api.ipify.org`) and mirror (`2ip.io` / `ifconfig.co`) egress IPs via HTTP proxy (for Check 11).
    public static func dualMirrorJSON(
        host: String,
        httpPort: Int,
        runner: CommandRunner = BoundedProcess()
    ) -> String {
        let proxyURL = "http://\(host):\(httpPort)"

        func fetchForeign() -> String? {
            for attempt in 0..<2 {
                let res = runner.run(
                    "/usr/bin/curl",
                    ["-s", "--max-time", "5", "-x", proxyURL, "-A", "curl/8.0", "https://api.ipify.org?format=json"],
                    timeout: 8.0
                )
                if res.succeeded,
                   let parsed = try? JSONValue.parse(string: res.stdout),
                   let ip = parsed["ip"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !ip.isEmpty {
                    return ip
                }
                if attempt == 0 { Thread.sleep(forTimeInterval: 0.5) }
            }
            return nil
        }

        func fetchMirror() -> String? {
            for attempt in 0..<2 {
                let res2 = runner.run(
                    "/usr/bin/curl",
                    ["-s", "--max-time", "5", "-x", proxyURL, "-A", "curl/8.0", "https://2ip.io"],
                    timeout: 8.0
                )
                if res2.succeeded, let extracted = extractFirstIPv4(res2.stdout) {
                    return extracted
                }
                let resFb = runner.run(
                    "/usr/bin/curl",
                    ["-s", "--max-time", "5", "-x", proxyURL, "-A", "curl/8.0", "https://ifconfig.co/json"],
                    timeout: 8.0
                )
                if resFb.succeeded,
                   let parsed = try? JSONValue.parse(string: resFb.stdout),
                   let ip = parsed["ip"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !ip.isEmpty {
                    return ip
                }
                if attempt == 0 { Thread.sleep(forTimeInterval: 0.5) }
            }
            return nil
        }

        let ipForeign: String?
        let ipMirror: String?
        if runner is BoundedProcess {
            let group = DispatchGroup()
            let queue = DispatchQueue.global(qos: .userInitiated)
            var _foreign: String? = nil
            var _mirror: String? = nil
            group.enter(); queue.async { _foreign = fetchForeign(); group.leave() }
            group.enter(); queue.async { _mirror = fetchMirror(); group.leave() }
            group.wait()
            ipForeign = _foreign
            ipMirror = _mirror
        } else {
            ipForeign = fetchForeign()
            ipMirror = fetchMirror()
        }

        let obj: JSONValue = .object([
            "foreign": ipForeign.map(JSONValue.string) ?? .null,
            "mirror": ipMirror.map(JSONValue.string) ?? .null,
        ])
        if let data = try? obj.encodeData(pretty: false, sortedKeys: false) {
            return String(decoding: data, as: UTF8.self)
        }
        return #"{"foreign":null,"mirror":null}"#
    }

    /// Perform raw SOCKS5h hostname resolution + connect probe (`api.anthropic.com:443`) for Check 5.
    public static func socks5RemoteDNSProbe(
        host: String,
        socksPort: Int,
        domain: String = "api.anthropic.com",
        targetPort: UInt16 = 443,
        timeoutMs: Int32 = 3000
    ) -> (ok: Bool, error: String?) {
        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(host, String(socksPort), &hints, &res) == 0, let first = res else {
            return (false, "getaddrinfo failed")
        }
        defer { freeaddrinfo(first) }

        let sock = socket(first.pointee.ai_family, first.pointee.ai_socktype, first.pointee.ai_protocol)
        guard sock >= 0 else { return (false, "socket failed") }
        defer { close(sock) }

        var noSigPipe: Int32 = 1
        _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(sock, F_GETFL, 0)
        if flags >= 0 { _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK) }

        let deadline = Date().timeIntervalSinceReferenceDate + Double(timeoutMs) / 1000.0
        func remMs() -> Int32 {
            let rem = deadline - Date().timeIntervalSinceReferenceDate
            return rem <= 0 ? 0 : Int32(min(rem * 1000.0, Double(Int32.max)))
        }

        let rc = connect(sock, first.pointee.ai_addr, first.pointee.ai_addrlen)
        if rc != 0 {
            guard errno == EINPROGRESS else { return (false, "connect failed (errno \(errno))") }
            var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
            guard poll(&pfd, 1, remMs()) > 0 else { return (false, "connect timed out") }
            var soErr: Int32 = 0
            var len = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(sock, SOL_SOCKET, SO_ERROR, &soErr, &len) == 0, soErr == 0 else {
                return (false, "connect error \(soErr)")
            }
        }

        func sendAll(_ bytes: [UInt8]) -> Bool {
            var offset = 0
            while offset < bytes.count {
                let r = remMs()
                if r <= 0 { return false }
                var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
                if poll(&pfd, 1, r) <= 0 { return false }
                let n = bytes.withUnsafeBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return -1 }
                    return Darwin.send(sock, base.advanced(by: offset), bytes.count - offset, 0)
                }
                if n > 0 { offset += n }
                else if n < 0 && (errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK) { continue }
                else { return false }
            }
            return true
        }

        func recvUpTo(_ count: Int) -> [UInt8] {
            let r = remMs()
            if r <= 0 { return [] }
            var pfd = pollfd(fd: sock, events: Int16(POLLIN), revents: 0)
            if poll(&pfd, 1, r) <= 0 { return [] }
            var buf = [UInt8](repeating: 0, count: count)
            let n = buf.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return Darwin.recv(sock, base, count, 0)
            }
            return n > 0 ? Array(buf[0..<n]) : []
        }

        // Greeting: VER=5, NMETHODS=1, NOAUTH=0
        guard sendAll([0x05, 0x01, 0x00]) else { return (false, "greeting send failed") }
        let greetResp = recvUpTo(2)
        guard greetResp.count >= 2, greetResp[0] == 0x05, greetResp[1] == 0x00 else {
            return (false, "greeting rejected")
        }

        let domBytes = Array(domain.utf8)
        guard domBytes.count <= 255 else { return (false, "domain too long") }
        var req: [UInt8] = [0x05, 0x01, 0x00, 0x03, UInt8(domBytes.count)]
        req.append(contentsOf: domBytes)
        req.append(UInt8((targetPort >> 8) & 0xFF))
        req.append(UInt8(targetPort & 0xFF))
        guard sendAll(req) else { return (false, "request send failed") }

        let resp = recvUpTo(10)
        return (resp.count >= 2 && resp[1] == 0x00, nil)
    }

    /// Print the machine-readable marker the audit parses; a missing marker means "no measurement".
    private static func emit(_ outcome: Outcome) -> Int32 {
        print("NUKERO_PROBE=\(outcome.rawValue)")
        return outcome.exitCode
    }

    /// CLI dispatcher for `nukero-cli audit-probe <mode> [args...]`.
    public static func runCLI(_ args: [String]) -> Int32 {
        guard let mode = args.first else { return 2 }
        let rest = Array(args.dropFirst())
        switch mode {
        case "tcp":
            guard rest.count >= 2, let port = Int(rest[1]) else { return 2 }
            let timeoutMs = rest.count >= 3 ? (Int32(rest[2]) ?? 1500) : 1500
            return emit(tcpProbe(host: rest[0], port: port, timeoutMs: timeoutMs))
        case "happ":
            return emit(combine([
                tcpProbe(host: "127.0.0.1", port: 10808, timeoutMs: 500),
                tcpProbe(host: "127.0.0.1", port: 10809, timeoutMs: 500),
            ]))
        case "udp-dns":
            guard rest.count >= 1 else { return 2 }
            let port = rest.count >= 2 ? (Int(rest[1]) ?? 53) : 53
            let timeoutMs = rest.count >= 3 ? (Int32(rest[2]) ?? 1000) : 1000
            return emit(udpDNSProbe(ip: rest[0], port: port, timeoutMs: timeoutMs))
        case "lan-dns-pair":
            guard rest.count >= 1 else { return 2 }
            let ip = rest[0]
            let group = DispatchGroup()
            let queue = DispatchQueue.global(qos: .userInitiated)
            var udpOutcome: Outcome = .noReply
            var tcpOutcome: Outcome = .noReply
            group.enter(); queue.async { udpOutcome = udpDNSProbe(ip: ip, port: 53, timeoutMs: 1000); group.leave() }
            group.enter(); queue.async { tcpOutcome = tcpProbe(host: ip, port: 853, timeoutMs: 1000); group.leave() }
            group.wait()
            return emit(combine([udpOutcome, tcpOutcome]))
        case "env":
            print(sandboxEnvJSON())
            return 0
        case "dual-mirror":
            guard rest.count >= 2, let httpPort = Int(rest[1]) else { return 2 }
            print(dualMirrorJSON(host: rest[0], httpPort: httpPort))
            return 0
        default:
            return 2
        }
    }

    private static func extractFirstIPv4(_ text: String) -> String? {
        guard let ipv4Regex else { return nil }
        let ns = text as NSString
        guard let match = ipv4Regex.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else {
            return nil
        }
        return ns.substring(with: match.range)
    }
}
