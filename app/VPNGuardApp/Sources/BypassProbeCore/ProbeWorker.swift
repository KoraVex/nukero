import CoreRuntime
import Darwin
import Foundation
import VPNGuardSchema

/// Single server entry sent to `vpnguard-probe` (`probeServers` operation).
public struct ProbeServerInput: Equatable, Sendable {
    public let id: String
    public let name: String
    public let host: String
    public let port: Int
    public let ip: String?
    public let awgProbeConfig: [String: JSONValue]?

    public init(
        id: String,
        name: String,
        host: String,
        port: Int,
        ip: String?,
        awgProbeConfig: [String: JSONValue]? = nil
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.ip = ip
        self.awgProbeConfig = awgProbeConfig
    }

    public func toJSONValue() -> JSONValue {
        var obj: [String: JSONValue] = [
            "id": .string(id),
            "name": .string(name),
            "host": .string(host),
            "port": .int(Int64(port)),
            "ip": ip.map(JSONValue.string) ?? .null,
        ]
        if let awgProbeConfig {
            obj["awgProbeConfig"] = .object(awgProbeConfig)
        } else {
            obj["awgProbeConfig"] = .null
        }
        return .object(obj)
    }

    public static func fromJSONValue(_ value: JSONValue) -> ProbeServerInput? {
        guard let obj = value.objectValue else { return nil }
        let id = obj["id"]?.stringValue ?? ""
        let name = obj["name"]?.stringValue ?? "Unnamed"
        let host = obj["host"]?.stringValue ?? ""
        let port = obj["port"]?.intValue ?? 443
        let ip = obj["ip"]?.stringValue
        let awgCfg = obj["awgProbeConfig"]?.objectValue
        return ProbeServerInput(
            id: id,
            name: name,
            host: host,
            port: port,
            ip: ip,
            awgProbeConfig: awgCfg
        )
    }
}

/// Result returned by `vpnguard-probe` for a single server.
public struct ProbeServerResult: Equatable, Sendable {
    public let id: String
    public let name: String
    public let host: String
    public let ip: String?
    public let port: Int
    public let latencyMs: Int?
    public let reachable: Bool
    public let error: String?

    public init(
        id: String,
        name: String,
        host: String,
        ip: String?,
        port: Int,
        latencyMs: Int?,
        reachable: Bool,
        error: String?
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.ip = ip
        self.port = port
        self.latencyMs = latencyMs
        self.reachable = reachable
        self.error = error
    }

    /// Serializes with explicit `null` for `ip`, `latencyMs`, `error` to match Python 1:1.
    public func toJSONValue() -> JSONValue {
        .object([
            "id": .string(id),
            "name": .string(name),
            "host": .string(host),
            "ip": ip.map(JSONValue.string) ?? .null,
            "port": .int(Int64(port)),
            "latencyMs": latencyMs.map { .int(Int64($0)) } ?? .null,
            "reachable": .bool(reachable),
            "error": error.map(JSONValue.string) ?? .null,
        ])
    }

    public static func fromJSONValue(_ value: JSONValue) -> ProbeServerResult? {
        guard let obj = value.objectValue else { return nil }
        return ProbeServerResult(
            id: obj["id"]?.stringValue ?? "",
            name: obj["name"]?.stringValue ?? "Unnamed",
            host: obj["host"]?.stringValue ?? "",
            ip: obj["ip"]?.stringValue,
            port: obj["port"]?.intValue ?? 443,
            latencyMs: obj["latencyMs"]?.intValue,
            reachable: obj["reachable"]?.boolValue ?? false,
            error: obj["error"]?.stringValue
        )
    }
}

/// Runs inside `vpnguard-probe` (dropped to GID 890 + UID `nobody` by `vpnguard-gid890-exec`).
///
/// Performs direct UDP/53 DNS queries, non-blocking TCP RTT probes, and `vpnguard-awg probe`
/// handshakes bound to the physical interface via `IP_BOUND_IF` (25) and `SO_NOSIGPIPE`.
public enum ProbeWorker {
    public static let ipBoundIfDarwin: Int32 = 25
    public static let defaultDNSServers: [String] = ["1.1.1.1", "8.8.8.8"]
    public static let defaultAWGBin: String = VPNGuardPaths.system.awgBin
    public static let defaultAWGTimeoutSec: TimeInterval = 3.0

    /// Direct UDP/53 A-record lookup bound to `ifIndex` (hard per-server monotonic timeout).
    /// Fails closed immediately on IPv6-only / unreachable routes without hanging.
    public static func directUDPDNSLookup(
        host: String,
        ifIndex: UInt32?,
        dnsServers: [String] = defaultDNSServers,
        timeout: TimeInterval = 2.5,
        port: UInt16 = 53
    ) -> [String] {
        let txId = UInt16.random(in: 1...UInt16.max)
        guard let query = try? DNSCodec.buildAQuery(hostname: host, txId: txId) else {
            return []
        }
        let perServerTimeout = max(0.05, timeout)

        for dnsIP in dnsServers {
            var targetAddr = sockaddr_in()
            targetAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            targetAddr.sin_family = sa_family_t(AF_INET)
            targetAddr.sin_port = port.bigEndian
            guard inet_pton(AF_INET, dnsIP, &targetAddr.sin_addr) == 1 else {
                continue
            }

            let sock = socket(AF_INET, SOCK_DGRAM, 0)
            guard sock >= 0 else { continue }
            defer { close(sock) }

            configureSocket(sock, ifIndex: ifIndex)

            let sent = query.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return withUnsafePointer(to: &targetAddr) { addrPtr in
                    addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        sendto(sock, base, raw.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            if sent < 0 {
                // Immediate ENETUNREACH / EHOSTUNREACH / EADDRNOTAVAIL on IPv6-only networks: fail closed.
                continue
            }

            let deadline = monotonicNow() + perServerTimeout
            var recvBuf = [UInt8](repeating: 0, count: 2048)

            while true {
                let remaining = deadline - monotonicNow()
                if remaining <= 0 { break }

                var pfd = pollfd(fd: sock, events: Int16(POLLIN), revents: 0)
                let waitMs = Int32(max(1.0, min(remaining * 1000.0, 60_000.0)))
                let ready = poll(&pfd, 1, waitMs)
                if ready < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if ready == 0 {
                    break
                }
                if (pfd.revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 {
                    break
                }

                var senderAddr = sockaddr_in()
                var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                let n = recvBuf.withUnsafeMutableBytes { raw -> Int in
                    guard let base = raw.baseAddress else { return -1 }
                    return withUnsafeMutablePointer(to: &senderAddr) { addrPtr in
                        addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                            recvfrom(sock, base, raw.count, 0, sa, &senderLen)
                        }
                    }
                }
                if n < 0 {
                    if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                    break
                }
                guard n > 0 else { break }

                // Verify reply originated from the exact DNS server we queried.
                guard senderAddr.sin_family == sa_family_t(AF_INET),
                      senderAddr.sin_addr.s_addr == targetAddr.sin_addr.s_addr else {
                    continue
                }

                let packet = Data(recvBuf[0..<n])
                let ips = DNSCodec.parseAResponse(packet: packet, expectedTxId: txId)
                if !ips.isEmpty {
                    return ips
                }
                break
            }
        }
        return []
    }

    /// Measure direct TCP handshake RTT (ms) optionally bound to physical interface via `IP_BOUND_IF`.
    public static func probeTCPRttSingle(
        targetIP: String,
        port: Int,
        ifIndex: UInt32?,
        timeout: TimeInterval = 2.0
    ) -> (latencyMs: Int?, error: String?) {
        guard (1...65535).contains(port) else {
            return (nil, "Invalid port: \(port)")
        }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        guard inet_pton(AF_INET, targetIP, &addr.sin_addr) == 1 else {
            return (nil, "Invalid IPv4 address")
        }

        let sock = socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else {
            return (nil, String(cString: strerror(errno)))
        }
        defer { close(sock) }

        configureSocket(sock, ifIndex: ifIndex)

        let effectiveTimeout = max(0.05, timeout)
        let t0 = monotonicNow()
        let deadline = t0 + effectiveTimeout

        let rc = withUnsafePointer(to: &addr) { addrPtr in
            addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                connect(sock, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }

        if rc == 0 {
            let ms = max(1, Int(((monotonicNow() - t0) * 1000.0).rounded()))
            return (ms, nil)
        }

        let connectErr = errno
        if connectErr != EINPROGRESS {
            return (nil, String(cString: strerror(connectErr)))
        }

        while true {
            let remaining = deadline - monotonicNow()
            if remaining <= 0 {
                return (nil, "timed out")
            }
            var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
            let waitMs = Int32(max(1.0, min(remaining * 1000.0, 60_000.0)))
            let ready = poll(&pfd, 1, waitMs)
            if ready < 0 {
                if errno == EINTR { continue }
                return (nil, String(cString: strerror(errno)))
            }
            if ready == 0 {
                return (nil, "timed out")
            }

            var soErr: Int32 = 0
            var soLen = socklen_t(MemoryLayout<Int32>.size)
            if getsockopt(sock, SOL_SOCKET, SO_ERROR, &soErr, &soLen) != 0 {
                return (nil, String(cString: strerror(errno)))
            }
            if soErr == 0 {
                let ms = max(1, Int(((monotonicNow() - t0) * 1000.0).rounded()))
                return (ms, nil)
            }
            return (nil, String(cString: strerror(soErr)))
        }
    }

    /// Measure AmneziaWG handshake RTT via `vpnguard-awg probe --bind-interface <iface>`.
    /// Config (with private key) is passed exclusively on stdin and never logged.
    public static func probeAWGHandshakeSingle(
        targetIP: String,
        port: Int,
        iface: String?,
        probeConfig: [String: JSONValue],
        awgBin: String = defaultAWGBin,
        timeout: TimeInterval = defaultAWGTimeoutSec,
        runner: CommandRunner = BoundedProcess()
    ) -> (latencyMs: Int?, error: String?) {
        guard let iface, !iface.isEmpty else {
            return (nil, "No physical interface for the AmneziaWG probe")
        }
        guard FileManager.default.fileExists(atPath: awgBin) else {
            return (nil, "vpnguard-awg is not installed")
        }

        var config = probeConfig
        var peer = config["peer"]?.objectValue ?? [:]
        peer["endpoint"] = .string("\(targetIP):\(port)")
        config["peer"] = .object(peer)

        guard let stdinData = try? JSONValue.object(config).encodeData() else {
            return (nil, "AmneziaWG probe failed")
        }

        let timeoutArg = formatCompactTimeout(timeout)
        let res = runner.run(
            awgBin,
            ["probe", "--bind-interface", iface, "--timeout", timeoutArg],
            stdin: stdinData,
            timeout: timeout + 2.0
        )

        if res.timedOut {
            return (nil, "AmneziaWG probe timed out")
        }

        let trimmed = res.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let lastLine = trimmed.components(separatedBy: .newlines).last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
              let parsed = try? JSONValue.parse(string: lastLine),
              let resultObj = parsed.objectValue else {
            return (nil, "AmneziaWG probe failed")
        }

        if resultObj["reachable"]?.boolValue == true,
           let latency = resultObj["latencyMs"]?.intValue {
            return (max(1, latency), nil)
        }
        let errMsg = resultObj["error"]?.stringValue
        return (nil, (errMsg?.isEmpty == false) ? errMsg : "No AmneziaWG handshake")
    }

    /// Probe all servers concurrently using a bounded GCD pool (`min(8, count)` workers),
    /// preserving original input order.
    public static func probeServers(
        items: [ProbeServerInput],
        iface: String?,
        ifIndex: UInt32?,
        timeout: TimeInterval = 2.0,
        awgBin: String = defaultAWGBin,
        awgTimeout: TimeInterval = defaultAWGTimeoutSec,
        dnsServers: [String] = defaultDNSServers,
        runner: CommandRunner = BoundedProcess()
    ) -> [ProbeServerResult] {
        guard !items.isEmpty else { return [] }

        let maxWorkers = min(8, items.count)
        let semaphore = DispatchSemaphore(value: maxWorkers)
        let group = DispatchGroup()
        let queue = DispatchQueue.global(qos: .userInitiated)
        let lock = NSLock()
        var results = [ProbeServerResult?](repeating: nil, count: items.count)

        for (index, item) in items.enumerated() {
            semaphore.wait()
            group.enter()
            queue.async {
                defer {
                    semaphore.signal()
                    group.leave()
                }
                let result = probeOne(
                    item: item,
                    iface: iface,
                    ifIndex: ifIndex,
                    timeout: timeout,
                    awgBin: awgBin,
                    awgTimeout: awgTimeout,
                    dnsServers: dnsServers,
                    runner: runner
                )
                lock.lock()
                results[index] = result
                lock.unlock()
            }
        }

        group.wait()
        return results.compactMap { $0 }
    }

    /// Execute one JSON worker request (`dnsLookup` or `probeServers`) and return a JSON response.
    public static func execute(requestJSON: String, runner: CommandRunner = BoundedProcess()) -> JSONValue {
        guard let parsed = try? JSONValue.parse(string: requestJSON),
              let obj = parsed.objectValue,
              let op = obj["op"]?.stringValue else {
            return .object(["ok": .bool(false), "error": .string("Invalid probe request JSON")])
        }

        switch op {
        case "dnsLookup":
            let host = (obj["host"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            guard !host.isEmpty else {
                return .object(["ok": .bool(true), "ips": .array([])])
            }
            let ifIndex = obj["ifIndex"]?.intValue.flatMap { $0 > 0 ? UInt32($0) : nil }
            let dnsServers = obj["dnsServers"]?.arrayValue?.compactMap { $0.stringValue }
            let timeout = obj["timeout"]?.doubleValue ?? 2.5
            let ips = directUDPDNSLookup(
                host: host,
                ifIndex: ifIndex,
                dnsServers: (dnsServers?.isEmpty == false) ? (dnsServers ?? defaultDNSServers) : defaultDNSServers,
                timeout: timeout
            )
            return .object([
                "ok": .bool(true),
                "ips": .array(ips.map(JSONValue.string)),
            ])

        case "probeServers":
            let rawItems = obj["servers"]?.arrayValue ?? []
            let items = rawItems.compactMap(ProbeServerInput.fromJSONValue)
            let iface = obj["iface"]?.stringValue
            let ifIndex = obj["ifIndex"]?.intValue.flatMap { $0 > 0 ? UInt32($0) : nil }
            let timeout = obj["timeout"]?.doubleValue ?? 2.0
            let awgBin = obj["awgBin"]?.stringValue ?? defaultAWGBin
            let awgTimeout = obj["awgTimeout"]?.doubleValue ?? defaultAWGTimeoutSec
            let dnsServers = obj["dnsServers"]?.arrayValue?.compactMap { $0.stringValue }

            let results = probeServers(
                items: items,
                iface: iface,
                ifIndex: ifIndex,
                timeout: timeout,
                awgBin: awgBin,
                awgTimeout: awgTimeout,
                dnsServers: (dnsServers?.isEmpty == false) ? (dnsServers ?? defaultDNSServers) : defaultDNSServers,
                runner: runner
            )
            return .object([
                "ok": .bool(true),
                "results": .array(results.map { $0.toJSONValue() }),
            ])

        case "fetchSubscription":
            let url = (obj["url"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            let userAgent = obj["userAgent"]?.stringValue ?? "VPNGuard/\(VPNGuardVersion.current)"
            let timeout = obj["timeout"]?.doubleValue ?? SubscriptionFetcher.defaultTimeoutSec
            switch SubscriptionFetcher.fetch(urlString: url, userAgent: userAgent, timeout: timeout, runner: runner) {
            case .success(let res):
                var headerObj: [String: JSONValue] = [:]
                for (k, v) in res.headers {
                    headerObj[k] = .string(v)
                }
                return .object([
                    "ok": .bool(true),
                    "statusCode": .int(Int64(res.statusCode)),
                    "headers": .object(headerObj),
                    "body": .string(res.body),
                ])
            case .failure(let err):
                return .object([
                    "ok": .bool(false),
                    "error": .string(SecretRedactor.redact("\(err.localizedDescription)")),
                ])
            }

        default:
            return .object(["ok": .bool(false), "error": .string("Unknown probe op: \(op)")])
        }
    }

    private static func probeOne(
        item: ProbeServerInput,
        iface: String?,
        ifIndex: UInt32?,
        timeout: TimeInterval,
        awgBin: String,
        awgTimeout: TimeInterval,
        dnsServers: [String],
        runner: CommandRunner
    ) -> ProbeServerResult {
        var ipAddr = item.ip
        if (ipAddr == nil || ipAddr?.isEmpty == true) && !item.host.isEmpty {
            let dnsIps = directUDPDNSLookup(
                host: item.host,
                ifIndex: ifIndex,
                dnsServers: dnsServers,
                timeout: min(timeout, 1.5)
            )
            ipAddr = dnsIps.first
        }

        guard let resolvedIP = ipAddr, !resolvedIP.isEmpty else {
            return ProbeServerResult(
                id: item.id,
                name: item.name,
                host: item.host,
                ip: nil,
                port: item.port,
                latencyMs: nil,
                reachable: false,
                error: "Failed to resolve server IPv4"
            )
        }

        let rtt: Int?
        let err: String?
        if let awgConfig = item.awgProbeConfig {
            (rtt, err) = probeAWGHandshakeSingle(
                targetIP: resolvedIP,
                port: item.port,
                iface: iface,
                probeConfig: awgConfig,
                awgBin: awgBin,
                timeout: awgTimeout,
                runner: runner
            )
        } else {
            (rtt, err) = probeTCPRttSingle(
                targetIP: resolvedIP,
                port: item.port,
                ifIndex: ifIndex,
                timeout: timeout
            )
        }

        return ProbeServerResult(
            id: item.id,
            name: item.name,
            host: item.host,
            ip: resolvedIP,
            port: item.port,
            latencyMs: rtt,
            reachable: rtt != nil,
            error: err
        )
    }

    private static func configureSocket(_ sock: Int32, ifIndex: UInt32?) {
        var noSigPipe: Int32 = 1
        _ = setsockopt(sock, SOL_SOCKET, SO_NOSIGPIPE, &noSigPipe, socklen_t(MemoryLayout<Int32>.size))
        let flags = fcntl(sock, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(sock, F_SETFL, flags | O_NONBLOCK)
        }
        if let ifIndex, ifIndex > 0 {
            var idx = ifIndex
            _ = setsockopt(sock, IPPROTO_IP, ipBoundIfDarwin, &idx, socklen_t(MemoryLayout<UInt32>.size))
        }
    }

    private static func formatCompactTimeout(_ timeout: TimeInterval) -> String {
        if timeout.rounded() == timeout {
            return String(Int(timeout))
        }
        return String(format: "%g", timeout)
    }

    private static func monotonicNow() -> TimeInterval {
        var ts = timespec()
        clock_gettime(CLOCK_MONOTONIC, &ts)
        return TimeInterval(ts.tv_sec) + TimeInterval(ts.tv_nsec) / 1_000_000_000.0
    }
}
