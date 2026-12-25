import CoreRuntime
import Darwin
import Foundation
import NukeroSchema

/// Runs true end-to-end HTTPS `generate_204` latency probes (cold liveness check, then a warm
/// request for the latency figure) for Xray servers inside the
/// unprivileged `nukero-probe` (`GID 890` + `nobody`) worker.
///
/// Design:
/// - Spawns ONE ephemeral `nukero-xray run -c stdin:` process per batch (up to 16 servers),
///   passing the JSON config strictly over stdin so zero secrets ever touch disk.
/// - Binds the egress outbound's `streamSettings.sockopt.interface` to the physical interface
///   (`en0`/`en5`) and substitutes pre-resolved IPv4 addresses, so probes bypass `utun99` even
///   while VPN is active.
/// - Reaps the ephemeral process unconditionally via `kill(pid, SIGKILL)` + `waitpid`, and keeps it in the
///   worker's own process group, so a worker killed on timeout (`BoundedProcess`) takes it along.
/// - Also supports probing an already-active local HTTP proxy (`127.0.0.1:18089`) with the exact
///   same `generate_204` URL-test metric so every server in the list is directly comparable.
public enum XrayURLProber {
    public static let batchSize = 32
    public static let defaultProbeURL = "https://www.gstatic.com/generate_204"
    public static let defaultProbeTimeout: TimeInterval = 4.0
    public static let startupWaitTimeout: TimeInterval = 2.0

    public struct BatchItem: Sendable {
        public let input: ProbeServerInput
        public let resolvedIP: String
        public let outbounds: [[String: JSONValue]]

        public init(input: ProbeServerInput, resolvedIP: String, outbounds: [[String: JSONValue]]) {
            self.input = input
            self.resolvedIP = resolvedIP
            self.outbounds = outbounds
        }
    }

    /// Budget for the second, measured request: it reuses the warmed connection, so it costs one
    /// round trip through the tunnel; a slower answer falls back to the cold figure.
    public static let warmProbeTimeout: TimeInterval = 2.5
    /// Cold attempts before a server counts as unreachable: one lost SYN or a slow first TLS
    /// handshake on a lossy mobile uplink must not paint a working server red.
    public static let coldAttempts = 2

    /// Upper bound of one `probeLocalHTTPProxy` call (cold attempts, then the warm request).
    public static func worstCaseProbeDuration(timeout: TimeInterval = defaultProbeTimeout) -> TimeInterval {
        Double(coldAttempts) * (timeout + 0.5) + warmProbeTimeout + 0.5
    }

    /// Probes an already-running local HTTP proxy (`127.0.0.1:<port>`) with `generate_204`
    /// ("unified delay", as Mihomo calls it).
    ///
    /// The first, cold request proves the whole path end to end (local proxy, the protocol's
    /// handshake to the server, the server's exit to the internet, TLS to the probe host) and is
    /// retried once on a timeout. The reported latency is a second request over the same
    /// keep-alive connection: one round trip through the tunnel, independent of how many
    /// handshakes a transport needs to start. That makes Xray figures comparable with each other
    /// and with the AmneziaWG handshake RTT; the cold time is reported only when the warm
    /// request fails.
    public static func probeLocalHTTPProxy(
        port: Int,
        probeURL: String = defaultProbeURL,
        timeout: TimeInterval = defaultProbeTimeout
    ) -> (latencyMs: Int?, error: String?) {
        guard let url = URL(string: probeURL), (1...65535).contains(port) else {
            return (nil, "invalid_probe_config")
        }

        let cfg = URLSessionConfiguration.ephemeral
        cfg.timeoutIntervalForRequest = timeout
        cfg.timeoutIntervalForResource = timeout
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        cfg.urlCache = nil
        cfg.requestCachePolicy = .reloadIgnoringLocalCacheData
        // One connection per probe host, so the warm request reuses the cold one.
        cfg.httpMaximumConnectionsPerHost = 1
        cfg.connectionProxyDictionary = [
            kCFNetworkProxiesHTTPEnable as String: true,
            kCFNetworkProxiesHTTPProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPPort as String: port,
            kCFNetworkProxiesHTTPSEnable as String: true,
            kCFNetworkProxiesHTTPSProxy as String: "127.0.0.1",
            kCFNetworkProxiesHTTPSPort as String: port,
        ]

        var coldMs: Int?
        var lastError: String?
        for _ in 0..<max(1, coldAttempts) {
            // A fresh session per cold attempt: a stuck connection is never reused.
            let session = URLSession(configuration: cfg, delegate: NoRedirectDelegate.shared, delegateQueue: nil)
            let cold = performRequest(session: session, url: url, timeout: timeout)
            if let ms = cold.latencyMs {
                coldMs = ms
                let warm = performRequest(session: session, url: url, timeout: min(timeout, warmProbeTimeout))
                session.invalidateAndCancel()
                return (warm.latencyMs ?? ms, nil)
            }
            session.invalidateAndCancel()
            lastError = cold.error
            // An HTTP error status is an answer, not a lost packet: retrying will not change it.
            if let err = cold.error, err.hasPrefix("http_") { break }
        }
        return (coldMs, lastError ?? "timeout")
    }

    /// `generate_204` endpoints must answer exactly 204: a captive portal or an intercepting
    /// middlebox answering 200/302 is not a working tunnel. Other URLs accept any 2xx.
    static func isSuccessfulProbeStatus(_ status: Int, url: URL) -> Bool {
        if url.path.hasSuffix("generate_204") {
            return status == 204
        }
        return (200...299).contains(status)
    }

    private static func performRequest(session: URLSession, url: URL,
                                       timeout: TimeInterval) -> (latencyMs: Int?, error: String?) {
        var req = URLRequest(url: url)
        req.timeoutInterval = timeout
        req.httpMethod = "GET"

        let sem = DispatchSemaphore(value: 0)
        let lock = NSLock()
        var resultMs: Int? = nil
        var resultErr: String? = nil

        let started = monotonicNow()
        let task = session.dataTask(with: req) { _, response, error in
            let elapsedMs = max(1, Int(((monotonicNow() - started) * 1000.0).rounded()))
            lock.lock()
            if let http = response as? HTTPURLResponse, isSuccessfulProbeStatus(http.statusCode, url: url) {
                resultMs = elapsedMs
                resultErr = nil
            } else if let http = response as? HTTPURLResponse {
                resultErr = "http_\(http.statusCode)"
            } else if let nsErr = error as NSError?, nsErr.code == NSURLErrorTimedOut {
                resultErr = "timeout"
            } else {
                resultErr = "proxy_unreachable"
            }
            lock.unlock()
            sem.signal()
        }
        task.resume()

        if sem.wait(timeout: .now() + timeout + 0.5) == .timedOut {
            task.cancel()
            return (nil, "timeout")
        }

        lock.lock()
        defer { lock.unlock() }
        return (resultMs, resultErr)
    }

    /// Probes all Xray items in batches of `batchSize` using a single ephemeral `nukero-xray`
    /// process per batch.
    public static func probeXrayItems(
        items: [BatchItem],
        xrayBin: String,
        iface: String?,
        probeURL: String = defaultProbeURL,
        timeout: TimeInterval = defaultProbeTimeout
    ) -> [ProbeServerResult] {
        guard !items.isEmpty else { return [] }
        guard FileManager.default.isExecutableFile(atPath: xrayBin) else {
            return items.map { item in
                ProbeServerResult(
                    id: item.input.id,
                    name: item.input.name,
                    host: item.input.host,
                    ip: item.resolvedIP,
                    port: item.input.port,
                    latencyMs: nil,
                    reachable: false,
                    error: "xray_binary_missing"
                )
            }
        }

        let safeItems = items.filter { item in
            let egress = item.outbounds.count >= 2 ? item.outbounds[1] : item.outbounds.first
            let proto = (egress?["protocol"]?.stringValue ?? "").lowercased()
            if (proto == "socks" || proto == "http") && SubscriptionSSRF.isForbiddenIP(item.resolvedIP) {
                return false
            }
            return true
        }
        let blockedResults: [ProbeServerResult] = items
            .filter { item in !safeItems.contains(where: { $0.input.id == item.input.id }) }
            .map { item in
                ProbeServerResult(
                    id: item.input.id, name: item.input.name, host: item.input.host,
                    ip: item.resolvedIP, port: item.input.port,
                    latencyMs: nil, reachable: false, error: "forbidden_proxy_ip"
                )
            }

        var allResults: [ProbeServerResult] = []
        allResults.reserveCapacity(items.count)

        var chunks: [[BatchItem]] = []
        var startIdx = 0
        while startIdx < safeItems.count {
            let endIdx = min(startIdx + batchSize, safeItems.count)
            chunks.append(Array(safeItems[startIdx..<endIdx]))
            startIdx = endIdx
        }

        if chunks.count <= 1 {
            if let chunk = chunks.first {
                allResults.append(contentsOf: probeBatch(
                    items: chunk,
                    xrayBin: xrayBin,
                    iface: iface,
                    probeURL: probeURL,
                    timeout: timeout
                ))
            }
        } else {
            // Run up to 2 ephemeral Xray batches concurrently; `startupLock` serializes only the
            // brief port-allocation + bind window so the kernel never hands out colliding ports.
            var chunkResults = [[ProbeServerResult]](repeating: [], count: chunks.count)
            let resultsLock = NSLock()
            let sem = DispatchSemaphore(value: 2)
            let group = DispatchGroup()
            let queue = DispatchQueue.global(qos: .userInitiated)
            for (idx, chunk) in chunks.enumerated() {
                group.enter()
                queue.async {
                    sem.wait()
                    defer {
                        sem.signal()
                        group.leave()
                    }
                    let res = probeBatch(
                        items: chunk,
                        xrayBin: xrayBin,
                        iface: iface,
                        probeURL: probeURL,
                        timeout: timeout
                    )
                    resultsLock.lock()
                    chunkResults[idx] = res
                    resultsLock.unlock()
                }
            }
            group.wait()
            for res in chunkResults {
                allResults.append(contentsOf: res)
            }
        }
        allResults.append(contentsOf: blockedResults)
        return allResults
    }

    /// Builds the multi-inbound/multi-outbound ephemeral Xray JSON config for a batch.
    /// Exposed as `public` for unit testing.
    public static func buildBatchConfig(
        items: [BatchItem],
        ports: [Int],
        iface: String?
    ) -> JSONValue {
        var inbounds: [JSONValue] = []
        var outbounds: [JSONValue] = []
        var rules: [JSONValue] = []

        for (idx, item) in items.enumerated() {
            guard idx < ports.count, !item.outbounds.isEmpty else { continue }
            let port = ports[idx]
            let inTag = "in-\(idx)"
            let outTag = "out-\(idx)"

            inbounds.append(.object([
                "tag": .string(inTag),
                "listen": .string("127.0.0.1"),
                "port": .int(Int64(port)),
                "protocol": .string("http"),
            ]))

            if item.outbounds.count >= 2 {
                // 2-hop chain: item.outbounds[0] is exit, item.outbounds[1] is entry relay
                let relayTag = "relay-\(idx)"
                var exitOut = item.outbounds[0]
                var relayOut = item.outbounds[1]

                exitOut["tag"] = .string(outTag)
                exitOut.removeValue(forKey: "sendThrough")
                setSockopt(on: &exitOut, dialerProxy: relayTag, iface: nil)

                relayOut["tag"] = .string(relayTag)
                relayOut.removeValue(forKey: "sendThrough")
                pinOutboundAddress(&relayOut, resolvedIP: item.resolvedIP)
                setSockopt(on: &relayOut, dialerProxy: nil, iface: iface)

                outbounds.append(.object(exitOut))
                outbounds.append(.object(relayOut))
            } else {
                // Single-hop Xray server
                var singleOut = item.outbounds[0]
                singleOut["tag"] = .string(outTag)
                singleOut.removeValue(forKey: "sendThrough")
                pinOutboundAddress(&singleOut, resolvedIP: item.resolvedIP)
                setSockopt(on: &singleOut, dialerProxy: nil, iface: iface)
                outbounds.append(.object(singleOut))
            }

            rules.append(.object([
                "type": .string("field"),
                "inboundTag": .array([.string(inTag)]),
                "outboundTag": .string(outTag),
            ]))
        }

        // Fail-closed fallback outbound
        outbounds.append(.object([
            "tag": .string("block"),
            "protocol": .string("blackhole"),
        ]))

        return .object([
            "log": .object(["loglevel": .string("none")]),
            "inbounds": .array(inbounds),
            "outbounds": .array(outbounds),
            "routing": .object([
                "domainStrategy": .string("AsIs"),
                "rules": .array(rules),
            ]),
        ])
    }

    // MARK: - Private batch runner

    /// Serializes `allocateEphemeralPorts -> spawnXrayWithStdin -> waitForLoopbackPorts` across
    /// concurrent batches so two ephemeral Xray processes never race for the same loopback port.
    private static let startupLock = NSLock()

    private static func probeBatch(
        items: [BatchItem],
        xrayBin: String,
        iface: String?,
        probeURL: String,
        timeout: TimeInterval
    ) -> [ProbeServerResult] {
        startupLock.lock()
        guard let ports = allocateEphemeralPorts(count: items.count) else {
            startupLock.unlock()
            return items.map {
                ProbeServerResult(
                    id: $0.input.id, name: $0.input.name, host: $0.input.host,
                    ip: $0.resolvedIP, port: $0.input.port,
                    latencyMs: nil, reachable: false, error: "port_allocation_failed"
                )
            }
        }

        let config = buildBatchConfig(items: items, ports: ports, iface: iface)
        guard let configData = try? config.encodeData(pretty: false, sortedKeys: false) else {
            startupLock.unlock()
            return items.map {
                ProbeServerResult(
                    id: $0.input.id, name: $0.input.name, host: $0.input.host,
                    ip: $0.resolvedIP, port: $0.input.port,
                    latencyMs: nil, reachable: false, error: "config_encode_failed"
                )
            }
        }

        guard let pid = spawnXrayWithStdin(xrayBin: xrayBin, configData: configData) else {
            startupLock.unlock()
            return items.map {
                ProbeServerResult(
                    id: $0.input.id, name: $0.input.name, host: $0.input.host,
                    ip: $0.resolvedIP, port: $0.input.port,
                    latencyMs: nil, reachable: false, error: "xray_spawn_failed"
                )
            }
        }

        defer {
            _ = Darwin.kill(pid, SIGKILL)
            var status: Int32 = 0
            while Darwin.waitpid(pid, &status, 0) < 0 && errno == EINTR {}
        }

        let portsReady = waitForLoopbackPorts(ports, pid: pid, timeout: startupWaitTimeout)
        startupLock.unlock()

        guard portsReady else {
            return items.map {
                ProbeServerResult(
                    id: $0.input.id, name: $0.input.name, host: $0.input.host,
                    ip: $0.resolvedIP, port: $0.input.port,
                    latencyMs: nil, reachable: false, error: "xray_start_timeout"
                )
            }
        }

        let lock = NSLock()
        var results = [ProbeServerResult?](repeating: nil, count: items.count)
        let group = DispatchGroup()
        let queue = DispatchQueue(label: "nukero.xray-url-probe", attributes: .concurrent)

        for (idx, item) in items.enumerated() {
            let port = ports[idx]
            group.enter()
            queue.async {
                let (rtt, err) = probeLocalHTTPProxy(port: port, probeURL: probeURL, timeout: timeout)
                let res = ProbeServerResult(
                    id: item.input.id,
                    name: item.input.name,
                    host: item.input.host,
                    ip: item.resolvedIP,
                    port: item.input.port,
                    latencyMs: rtt,
                    reachable: rtt != nil,
                    error: err
                )
                lock.lock()
                results[idx] = res
                lock.unlock()
                group.leave()
            }
        }
        group.wait()

        return results.compactMap { $0 }
    }

    /// Spawns `<xrayBin> run -c stdin:` in the worker's process group (never a new one: it would survive
    /// `BoundedProcess` killing a timed-out worker's group), feeds `configData` over stdin, and closes stdin
    /// immediately so Xray starts serving. No other descriptor of the worker is inherited.
    private static func spawnXrayWithStdin(xrayBin: String, configData: Data) -> pid_t? {
        var inPipe: [Int32] = [-1, -1]
        guard Darwin.pipe(&inPipe) == 0 else { return nil }

        let devNull = Darwin.open("/dev/null", O_WRONLY)
        guard devNull >= 0 else {
            Darwin.close(inPipe[0])
            Darwin.close(inPipe[1])
            return nil
        }

        var fileActions: posix_spawn_file_actions_t? = nil
        posix_spawn_file_actions_init(&fileActions)
        defer { posix_spawn_file_actions_destroy(&fileActions) }

        posix_spawn_file_actions_adddup2(&fileActions, inPipe[0], STDIN_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, devNull, STDOUT_FILENO)
        posix_spawn_file_actions_adddup2(&fileActions, devNull, STDERR_FILENO)
        posix_spawn_file_actions_addclose(&fileActions, inPipe[0])
        posix_spawn_file_actions_addclose(&fileActions, inPipe[1])
        posix_spawn_file_actions_addclose(&fileActions, devNull)

        var attr: posix_spawnattr_t? = nil
        posix_spawnattr_init(&attr)
        defer { posix_spawnattr_destroy(&attr) }
        posix_spawnattr_setflags(&attr, Int16(POSIX_SPAWN_CLOEXEC_DEFAULT))

        let args = [xrayBin, "run", "-c", "stdin:"]
        var cArgs: [UnsafeMutablePointer<CChar>?] = args.map { strdup($0) }
        cArgs.append(nil)
        defer {
            for ptr in cArgs where ptr != nil { free(ptr) }
        }

        var cEnv: [UnsafeMutablePointer<CChar>?] = [
            strdup("PATH=/usr/bin:/bin"),
            strdup("LANG=C"),
            nil,
        ]
        defer {
            for ptr in cEnv where ptr != nil { free(ptr) }
        }

        var pid: pid_t = 0
        let rc = posix_spawn(&pid, xrayBin, &fileActions, &attr, &cArgs, &cEnv)

        Darwin.close(inPipe[0])
        Darwin.close(devNull)

        guard rc == 0, pid > 0 else {
            Darwin.close(inPipe[1])
            return nil
        }

        // Prevent SIGPIPE if xray exits before consuming the full config.
        _ = Darwin.fcntl(inPipe[1], F_SETNOSIGPIPE, 1)

        // Write full config JSON to stdin and close so Xray sees EOF and starts.
        configData.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < raw.count {
                let n = Darwin.write(inPipe[1], base.advanced(by: offset), raw.count - offset)
                if n < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if n == 0 { break }
                offset += n
            }
        }
        Darwin.close(inPipe[1])
        return pid
    }

    private static func allocateEphemeralPorts(count: Int) -> [Int]? {
        var socks: [Int32] = []
        var ports: [Int] = []
        socks.reserveCapacity(count)
        ports.reserveCapacity(count)
        defer {
            for s in socks { Darwin.close(s) }
        }

        for _ in 0..<count {
            let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
            guard sock >= 0 else { return nil }
            var one: Int32 = 1
            _ = setsockopt(sock, SOL_SOCKET, SO_REUSEADDR, &one, socklen_t(MemoryLayout<Int32>.size))

            var addr = sockaddr_in()
            addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            addr.sin_family = sa_family_t(AF_INET)
            addr.sin_port = 0
            addr.sin_addr.s_addr = inet_addr("127.0.0.1")

            let bindRes = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.bind(sock, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
            guard bindRes == 0 else {
                Darwin.close(sock)
                return nil
            }

            var bound = sockaddr_in()
            var len = socklen_t(MemoryLayout<sockaddr_in>.size)
            let nameRes = withUnsafeMutablePointer(to: &bound) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                    Darwin.getsockname(sock, sa, &len)
                }
            }
            guard nameRes == 0 else {
                Darwin.close(sock)
                return nil
            }
            socks.append(sock)
            ports.append(Int(UInt16(bigEndian: bound.sin_port)))
        }
        return ports
    }

    private static func waitForLoopbackPorts(_ ports: [Int], pid: pid_t, timeout: TimeInterval) -> Bool {
        guard !ports.isEmpty else { return true }
        let deadline = monotonicNow() + timeout
        var readyIdx = 0
        while monotonicNow() < deadline {
            var status: Int32 = 0
            if Darwin.waitpid(pid, &status, WNOHANG) > 0 {
                return false
            }
            while readyIdx < ports.count {
                if canConnectLoopback(port: ports[readyIdx]) {
                    readyIdx += 1
                } else {
                    break
                }
            }
            if readyIdx == ports.count {
                return true
            }
            usleep(5_000)
        }
        return false
    }

    private static func canConnectLoopback(port: Int) -> Bool {
        let sock = Darwin.socket(AF_INET, SOCK_STREAM, 0)
        guard sock >= 0 else { return false }
        defer { Darwin.close(sock) }
        let flags = Darwin.fcntl(sock, F_GETFL, 0)
        if flags >= 0 {
            _ = Darwin.fcntl(sock, F_SETFL, flags | O_NONBLOCK)
        }
        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = UInt16(port).bigEndian
        addr.sin_addr.s_addr = inet_addr("127.0.0.1")
        let rc = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.connect(sock, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        if rc == 0 { return true }
        guard errno == EINPROGRESS else { return false }
        var pfd = pollfd(fd: sock, events: Int16(POLLOUT), revents: 0)
        guard Darwin.poll(&pfd, 1, 20) > 0, (pfd.revents & Int16(POLLOUT)) != 0 else {
            return false
        }
        var soErr: Int32 = 0
        var soLen = socklen_t(MemoryLayout<Int32>.size)
        guard Darwin.getsockopt(sock, SOL_SOCKET, SO_ERROR, &soErr, &soLen) == 0 else {
            return false
        }
        return soErr == 0
    }

    private static func pinOutboundAddress(_ outbound: inout [String: JSONValue], resolvedIP: String) {
        guard !resolvedIP.isEmpty, BypassProbeClient.isIPv4Literal(resolvedIP) else { return }
        guard var settings = outbound["settings"]?.objectValue else { return }
        var originalHost: String?
        if var vnext = settings["vnext"]?.arrayValue, !vnext.isEmpty, var first = vnext[0].objectValue {
            originalHost = first["address"]?.stringValue
            first["address"] = .string(resolvedIP)
            vnext[0] = .object(first)
            settings["vnext"] = .array(vnext)
            outbound["settings"] = .object(settings)
        } else if var servers = settings["servers"]?.arrayValue, !servers.isEmpty, var first = servers[0].objectValue {
            originalHost = first["address"]?.stringValue
            first["address"] = .string(resolvedIP)
            servers[0] = .object(first)
            settings["servers"] = .array(servers)
            outbound["settings"] = .object(settings)
        } else if let addr = settings["address"]?.stringValue {
            originalHost = addr
            settings["address"] = .string(resolvedIP)
            outbound["settings"] = .object(settings)
        }

        // Preserve TLS SNI when substituting a domain address with its resolved IPv4.
        if let host = originalHost, !host.isEmpty, !BypassProbeClient.isIPv4Literal(host),
           var stream = outbound["streamSettings"]?.objectValue,
           stream["security"]?.stringValue == "tls" {
            var tls = stream["tlsSettings"]?.objectValue ?? [:]
            if (tls["serverName"]?.stringValue ?? "").isEmpty {
                tls["serverName"] = .string(host)
                stream["tlsSettings"] = .object(tls)
                outbound["streamSettings"] = .object(stream)
            }
        }
    }

    private static func setSockopt(
        on outbound: inout [String: JSONValue],
        dialerProxy: String?,
        iface: String?
    ) {
        var stream = outbound["streamSettings"]?.objectValue ?? [:]
        var sockopt = stream["sockopt"]?.objectValue ?? [:]
        if let dialerProxy {
            sockopt["dialerProxy"] = .string(dialerProxy)
            sockopt.removeValue(forKey: "interface")
        } else {
            sockopt.removeValue(forKey: "dialerProxy")
            if let iface, !iface.isEmpty {
                sockopt["interface"] = .string(iface)
            }
        }
        stream["sockopt"] = .object(sockopt)
        outbound["streamSettings"] = .object(stream)
    }

    private static func monotonicNow() -> TimeInterval {
        var ts = timespec()
        clock_gettime(CLOCK_MONOTONIC, &ts)
        return TimeInterval(ts.tv_sec) + TimeInterval(ts.tv_nsec) / 1_000_000_000.0
    }
}
