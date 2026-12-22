import CoreRuntime
import Darwin
import Foundation
import NukeroSchema

/// Single server entry sent to `nukero-probe` (`probeServers` operation).
public struct ProbeServerInput: Equatable, Sendable {
    public let id: String
    public let name: String
    public let host: String
    public let port: Int
    public let ip: String?
    public let awgProbeConfig: [String: JSONValue]?
    /// Optional Xray outbounds for true end-to-end URL-test (`[exit]` or `[exit, relay]`).
    public let xrayProbeOutbounds: [[String: JSONValue]]?
    /// Optional loopback HTTP proxy port (`18089`) to probe an already-active engine directly.
    public let useLocalProxyPort: Int?

    public init(
        id: String,
        name: String,
        host: String,
        port: Int,
        ip: String?,
        awgProbeConfig: [String: JSONValue]? = nil,
        xrayProbeOutbounds: [[String: JSONValue]]? = nil,
        useLocalProxyPort: Int? = nil
    ) {
        self.id = id
        self.name = name
        self.host = host
        self.port = port
        self.ip = ip
        self.awgProbeConfig = awgProbeConfig
        self.xrayProbeOutbounds = xrayProbeOutbounds
        self.useLocalProxyPort = useLocalProxyPort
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
        if let xrayProbeOutbounds, !xrayProbeOutbounds.isEmpty {
            obj["xrayProbeOutbounds"] = .array(xrayProbeOutbounds.map(JSONValue.object))
        }
        if let useLocalProxyPort {
            obj["useLocalProxyPort"] = .int(Int64(useLocalProxyPort))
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
        let xrayOuts = obj["xrayProbeOutbounds"]?.arrayValue?.compactMap { $0.objectValue }
        let localProxyPort = obj["useLocalProxyPort"]?.intValue
        return ProbeServerInput(
            id: id,
            name: name,
            host: host,
            port: port,
            ip: ip,
            awgProbeConfig: awgCfg,
            xrayProbeOutbounds: (xrayOuts?.isEmpty == false) ? xrayOuts : nil,
            useLocalProxyPort: localProxyPort
        )
    }
}

/// Result returned by `nukero-probe` for a single server.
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

/// Runs inside `nukero-probe` (dropped to GID 890 + UID `nobody` by `nukero-gid890-exec`).
///
/// Performs direct UDP/53 DNS queries, non-blocking TCP RTT probes, and `nukero-awg probe`
/// handshakes bound to the physical interface via `IP_BOUND_IF` (25) and `SO_NOSIGPIPE`.
public enum ProbeWorker {
    public static let ipBoundIfDarwin: Int32 = 25
    public static let defaultDNSServers: [String] = ["1.1.1.1", "8.8.8.8"]
    public static let defaultAWGBin: String = NukeroPaths.system.awgBin
    public static let defaultAWGTimeoutSec: TimeInterval = 3.0
    public static let defaultXrayBin: String = NukeroPaths.system.xrayBin
    public static let defaultURLTestTimeoutSec: TimeInterval = XrayURLProber.defaultProbeTimeout

    /// Direct UDP/53 A-record lookup bound to `ifIndex` (hard per-server monotonic timeout).
    /// Fails closed immediately on IPv6-only / unreachable routes without hanging.
    public static func directUDPDNSLookup(
        host: String,
        ifIndex: UInt32?,
        dnsServers: [String] = defaultDNSServers,
        timeout: TimeInterval = 2.5,
        port: UInt16 = 53
    ) -> [String] {
        let perServerTimeout = max(0.05, timeout)

        // Hedged UDP DNS when >= 2 servers are configured: fire server 0 immediately,
        // and if it hasn't answered with A-records within 250 ms, fire server 1 in parallel
        // on a second IP_BOUND_IF socket with a distinct txId, polling both via poll().
        struct PendingDNS {
            let sock: Int32
            let targetAddr: sockaddr_in
            let txId: UInt16
            var done: Bool = false
        }

        var validServers: [(ip: String, addr: sockaddr_in)] = []
        for dnsIP in dnsServers {
            var targetAddr = sockaddr_in()
            targetAddr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
            targetAddr.sin_family = sa_family_t(AF_INET)
            targetAddr.sin_port = port.bigEndian
            if inet_pton(AF_INET, dnsIP, &targetAddr.sin_addr) == 1 {
                validServers.append((dnsIP, targetAddr))
            }
        }
        guard !validServers.isEmpty else { return [] }

        func openAndSend(server: (ip: String, addr: sockaddr_in), usedTxIds: Set<UInt16>) -> PendingDNS? {
            var txId = UInt16.random(in: 1...UInt16.max)
            while usedTxIds.contains(txId) {
                txId = UInt16.random(in: 1...UInt16.max)
            }
            guard let query = try? DNSCodec.buildAQuery(hostname: host, txId: txId) else { return nil }
            let sock = socket(AF_INET, SOCK_DGRAM, 0)
            guard sock >= 0 else { return nil }
            configureSocket(sock, ifIndex: ifIndex)
            var target = server.addr
            let sent = query.withUnsafeBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return withUnsafePointer(to: &target) { addrPtr in
                    addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        sendto(sock, base, raw.count, 0, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
                    }
                }
            }
            if sent < 0 {
                close(sock)
                return nil
            }
            return PendingDNS(sock: sock, targetAddr: target, txId: txId)
        }

        // Fast path: 1 server (no hedging needed) or hedged path for >= 2 servers.
        if validServers.count >= 2 {
            var pending: [PendingDNS] = []
            defer {
                for p in pending { close(p.sock) }
            }
            var usedTxIds = Set<UInt16>()
            var nextServerIdx = 0
            let hedgeDelay = min(0.25, perServerTimeout * 0.5)
            let start = monotonicNow()
            let totalDeadline = start + perServerTimeout

            if let first = openAndSend(server: validServers[0], usedTxIds: usedTxIds) {
                usedTxIds.insert(first.txId)
                pending.append(first)
                nextServerIdx = 1
            } else if let second = openAndSend(server: validServers[1], usedTxIds: usedTxIds) {
                usedTxIds.insert(second.txId)
                pending.append(second)
                nextServerIdx = 2
            } else {
                return []
            }

            var hedgeAt: TimeInterval? = (nextServerIdx < validServers.count) ? (start + hedgeDelay) : nil
            var recvBuf = [UInt8](repeating: 0, count: 2048)

            while true {
                let now = monotonicNow()
                if now >= totalDeadline { break }

                if let hAt = hedgeAt, now >= hAt, nextServerIdx < validServers.count {
                    if let extra = openAndSend(server: validServers[nextServerIdx], usedTxIds: usedTxIds) {
                        usedTxIds.insert(extra.txId)
                        pending.append(extra)
                    }
                    nextServerIdx += 1
                    hedgeAt = (nextServerIdx < validServers.count) ? (now + hedgeDelay) : nil
                }

                let activeIndices = pending.indices.filter { !pending[$0].done }
                if activeIndices.isEmpty {
                    // All currently active sockets finished with empty/NXDOMAIN; launch next server immediately if any.
                    if nextServerIdx < validServers.count {
                        if let extra = openAndSend(server: validServers[nextServerIdx], usedTxIds: usedTxIds) {
                            usedTxIds.insert(extra.txId)
                            pending.append(extra)
                        }
                        nextServerIdx += 1
                        hedgeAt = (nextServerIdx < validServers.count) ? (monotonicNow() + hedgeDelay) : nil
                        continue
                    }
                    break
                }

                var pfds = activeIndices.map { pollfd(fd: pending[$0].sock, events: Int16(POLLIN), revents: 0) }
                let nextWake = hedgeAt.map { min(totalDeadline, $0) } ?? totalDeadline
                let remaining = max(0.001, nextWake - monotonicNow())
                let waitMs = Int32(max(1.0, min(remaining * 1000.0, 60_000.0)))
                let ready = pfds.withUnsafeMutableBufferPointer { buf -> Int32 in
                    guard let base = buf.baseAddress else { return -1 }
                    return poll(base, nfds_t(buf.count), waitMs)
                }
                if ready < 0 {
                    if errno == EINTR { continue }
                    break
                }
                if ready == 0 {
                    continue
                }

                for (pfdIdx, pIdx) in activeIndices.enumerated() {
                    let rev = pfds[pfdIdx].revents
                    if rev == 0 { continue }
                    if (rev & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 {
                        pending[pIdx].done = true
                        continue
                    }
                    var senderAddr = sockaddr_in()
                    var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
                    let n = recvBuf.withUnsafeMutableBytes { raw -> Int in
                        guard let base = raw.baseAddress else { return -1 }
                        return withUnsafeMutablePointer(to: &senderAddr) { addrPtr in
                            addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                                recvfrom(pending[pIdx].sock, base, raw.count, 0, sa, &senderLen)
                            }
                        }
                    }
                    if n < 0 {
                        if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                        pending[pIdx].done = true
                        continue
                    }
                    guard n > 0 else {
                        pending[pIdx].done = true
                        continue
                    }
                    guard senderAddr.sin_family == sa_family_t(AF_INET),
                          senderAddr.sin_addr.s_addr == pending[pIdx].targetAddr.sin_addr.s_addr,
                          senderAddr.sin_port == pending[pIdx].targetAddr.sin_port else {
                        continue
                    }
                    let packet = Data(recvBuf[0..<n])
                    let ips = DNSCodec.parseAResponse(packet: packet, expectedTxId: pending[pIdx].txId)
                    if !ips.isEmpty {
                        return ips
                    }
                    // Empty/NXDOMAIN from this server: mark done and let the hedge/next server answer.
                    pending[pIdx].done = true
                    if nextServerIdx < validServers.count {
                        hedgeAt = monotonicNow()
                    }
                }
            }
            return []
        }

        // Single-server path (no hedging)
        let server = validServers[0]
        guard let single = openAndSend(server: server, usedTxIds: []) else { return [] }
        defer { close(single.sock) }
        let deadline = monotonicNow() + perServerTimeout
        var recvBuf = [UInt8](repeating: 0, count: 2048)

        while true {
            let remaining = deadline - monotonicNow()
            if remaining <= 0 { break }

            var pfd = pollfd(fd: single.sock, events: Int16(POLLIN), revents: 0)
            let waitMs = Int32(max(1.0, min(remaining * 1000.0, 60_000.0)))
            let ready = poll(&pfd, 1, waitMs)
            if ready < 0 {
                if errno == EINTR { continue }
                break
            }
            if ready == 0 { break }
            if (pfd.revents & Int16(POLLERR | POLLHUP | POLLNVAL)) != 0 { break }

            var senderAddr = sockaddr_in()
            var senderLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = recvBuf.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return withUnsafeMutablePointer(to: &senderAddr) { addrPtr in
                    addrPtr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        recvfrom(single.sock, base, raw.count, 0, sa, &senderLen)
                    }
                }
            }
            if n < 0 {
                if errno == EINTR || errno == EAGAIN || errno == EWOULDBLOCK { continue }
                break
            }
            guard n > 0 else { break }

            guard senderAddr.sin_family == sa_family_t(AF_INET),
                  senderAddr.sin_addr.s_addr == single.targetAddr.sin_addr.s_addr,
                  senderAddr.sin_port == single.targetAddr.sin_port else {
                continue
            }

            let packet = Data(recvBuf[0..<n])
            let ips = DNSCodec.parseAResponse(packet: packet, expectedTxId: single.txId)
            if !ips.isEmpty {
                return ips
            }
            break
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

    /// Measure AmneziaWG handshake RTT via `nukero-awg probe --bind-interface <iface>`.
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
            return (nil, "nukero-awg is not installed")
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

    /// Probe all servers concurrently, using:
    /// - Direct local HTTP proxy `generate_204` for items with `useLocalProxyPort` (active server),
    /// - Batched ephemeral `nukero-xray` `generate_204` URL-test for items with `xrayProbeOutbounds`,
    /// - `nukero-awg probe` / TCP RTT for AmneziaWG and legacy items,
    /// preserving original input order.
    public static func probeServers(
        items: [ProbeServerInput],
        iface: String?,
        ifIndex: UInt32?,
        timeout: TimeInterval = 2.0,
        awgBin: String = defaultAWGBin,
        awgTimeout: TimeInterval = defaultAWGTimeoutSec,
        xrayBin: String = defaultXrayBin,
        urlTestTimeout: TimeInterval = defaultURLTestTimeoutSec,
        probeURL: String = XrayURLProber.defaultProbeURL,
        dnsServers: [String] = defaultDNSServers,
        runner: CommandRunner = BoundedProcess()
    ) -> [ProbeServerResult] {
        guard !items.isEmpty else { return [] }

        let lock = NSLock()
        var results = [ProbeServerResult?](repeating: nil, count: items.count)
        let group = DispatchGroup()
        let queue = DispatchQueue.global(qos: .userInitiated)

        var xrayIndicesAndItems: [(index: Int, item: ProbeServerInput)] = []
        var otherIndicesAndItems: [(index: Int, item: ProbeServerInput)] = []

        for (index, item) in items.enumerated() {
            if let localPort = item.useLocalProxyPort {
                group.enter()
                queue.async {
                    let (rtt, err) = XrayURLProber.probeLocalHTTPProxy(
                        port: localPort,
                        probeURL: probeURL,
                        timeout: urlTestTimeout
                    )
                    let res = ProbeServerResult(
                        id: item.id,
                        name: item.name,
                        host: item.host,
                        ip: item.ip,
                        port: item.port,
                        latencyMs: rtt,
                        reachable: rtt != nil,
                        error: err
                    )
                    lock.lock()
                    results[index] = res
                    lock.unlock()
                    group.leave()
                }
            } else if let outs = item.xrayProbeOutbounds, !outs.isEmpty {
                xrayIndicesAndItems.append((index, item))
            } else {
                otherIndicesAndItems.append((index, item))
            }
        }

        // Run batched ephemeral Xray URL-test concurrently with other probes
        if !xrayIndicesAndItems.isEmpty {
            group.enter()
            queue.async {
                // Pre-resolve unique uncached hostnames in parallel (bounded concurrency 16)
                var uniqueHosts = Set<String>()
                for entry in xrayIndicesAndItems {
                    let item = entry.item
                    if (item.ip ?? "").isEmpty && !item.host.isEmpty {
                        uniqueHosts.insert(item.host)
                    }
                }
                var resolvedHosts: [String: String] = [:]
                if !uniqueHosts.isEmpty {
                    let dnsLock = NSLock()
                    let dnsGroup = DispatchGroup()
                    let dnsSem = DispatchSemaphore(value: 16)
                    let dnsTimeout = min(timeout, 2.0)
                    for host in uniqueHosts {
                        dnsGroup.enter()
                        queue.async {
                            dnsSem.wait()
                            defer {
                                dnsSem.signal()
                                dnsGroup.leave()
                            }
                            let ips = directUDPDNSLookup(
                                host: host,
                                ifIndex: ifIndex,
                                dnsServers: dnsServers,
                                timeout: dnsTimeout
                            )
                            if let first = ips.first, !first.isEmpty {
                                dnsLock.lock()
                                resolvedHosts[host] = first
                                dnsLock.unlock()
                            }
                        }
                    }
                    dnsGroup.wait()
                }

                var batchItems: [XrayURLProber.BatchItem] = []
                var batchIndexMap: [Int] = []
                for entry in xrayIndicesAndItems {
                    let item = entry.item
                    let resolvedIP: String?
                    if let cached = item.ip, !cached.isEmpty {
                        resolvedIP = cached
                    } else if !item.host.isEmpty {
                        resolvedIP = resolvedHosts[item.host]
                    } else {
                        resolvedIP = nil
                    }

                    guard let ip = resolvedIP, !ip.isEmpty,
                          let outs = item.xrayProbeOutbounds, !outs.isEmpty else {
                        lock.lock()
                        results[entry.index] = ProbeServerResult(
                            id: item.id,
                            name: item.name,
                            host: item.host,
                            ip: nil,
                            port: item.port,
                            latencyMs: nil,
                            reachable: false,
                            error: "DNS resolution failed"
                        )
                        lock.unlock()
                        continue
                    }
                    batchItems.append(XrayURLProber.BatchItem(input: item, resolvedIP: ip, outbounds: outs))
                    batchIndexMap.append(entry.index)
                }

                if !batchItems.isEmpty {
                    let probed = XrayURLProber.probeXrayItems(
                        items: batchItems,
                        xrayBin: xrayBin,
                        iface: iface,
                        probeURL: probeURL,
                        timeout: urlTestTimeout
                    )
                    lock.lock()
                    for (pos, res) in probed.enumerated() where pos < batchIndexMap.count {
                        results[batchIndexMap[pos]] = res
                    }
                    lock.unlock()
                }
                group.leave()
            }
        }

        // Run AWG & legacy TCP probes with bounded concurrency
        if !otherIndicesAndItems.isEmpty {
            let maxWorkers = min(8, otherIndicesAndItems.count)
            let semaphore = DispatchSemaphore(value: maxWorkers)
            for entry in otherIndicesAndItems {
                semaphore.wait()
                group.enter()
                queue.async {
                    defer {
                        semaphore.signal()
                        group.leave()
                    }
                    let result = probeOne(
                        item: entry.item,
                        iface: iface,
                        ifIndex: ifIndex,
                        timeout: timeout,
                        awgBin: awgBin,
                        awgTimeout: awgTimeout,
                        dnsServers: dnsServers,
                        runner: runner
                    )
                    lock.lock()
                    results[entry.index] = result
                    lock.unlock()
                }
            }
        }

        group.wait()
        return results.compactMap { $0 }
    }

    /// URL-test target and timeout of a `probeServers` request. Defence in depth: the worker itself
    /// accepts only the closed `PingProbeTarget` list (anything else falls back to the default
    /// target) and a timeout within 1...15 s, whatever the root client sends.
    public static func urlTestParameters(from obj: [String: JSONValue]) -> (url: String, timeout: TimeInterval) {
        let requested = obj["urlTestTimeout"]?.doubleValue ?? defaultURLTestTimeoutSec
        let timeout = min(Double(PingSettings.timeoutRange.upperBound), max(1.0, requested.isFinite ? requested : defaultURLTestTimeoutSec))
        let url = obj["probeURL"]?.stringValue.flatMap { PingProbeTarget.matching(url: $0)?.url } ?? XrayURLProber.defaultProbeURL
        return (url, timeout)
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
            let xrayBin = obj["xrayBin"]?.stringValue ?? defaultXrayBin
            let (probeURL, urlTestTimeout) = urlTestParameters(from: obj)
            let dnsServers = obj["dnsServers"]?.arrayValue?.compactMap { $0.stringValue }

            let results = probeServers(
                items: items,
                iface: iface,
                ifIndex: ifIndex,
                timeout: timeout,
                awgBin: awgBin,
                awgTimeout: awgTimeout,
                xrayBin: xrayBin,
                urlTestTimeout: urlTestTimeout,
                probeURL: probeURL,
                dnsServers: (dnsServers?.isEmpty == false) ? (dnsServers ?? defaultDNSServers) : defaultDNSServers,
                runner: runner
            )
            return .object([
                "ok": .bool(true),
                "results": .array(results.map { $0.toJSONValue() }),
            ])

        case "physicalEgressIP":
            guard let iface = obj["iface"]?.stringValue, !iface.isEmpty,
                  iface.range(of: #"^en\d+$"#, options: .regularExpression) != nil else {
                return .object(["ok": .bool(false), "stage": .string(EgressFailure.interface.rawValue),
                                "error": .string("Invalid or missing physical interface")])
            }
            let timeout = min(15.0, max(2.0, obj["timeout"]?.doubleValue ?? 8.0))
            switch PhysicalEgressIPFetcher.fetch(interfaceName: iface, timeout: timeout) {
            case .success(let ip):
                return .object(["ok": .bool(true), "ip": .string(ip)])
            case .failure(let failure):
                return .object(["ok": .bool(false), "stage": .string(failure.rawValue),
                                "error": .string("Reference request failed at stage \(failure.rawValue)")])
            }

        case "fetchSubscription":
            let url = (obj["url"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
            // Closed list only: the worker re-validates the id, never a free-form header value.
            let userAgent: SubscriptionUserAgent
            do {
                userAgent = try SubscriptionUserAgent.parse(obj["userAgent"]?.stringValue)
            } catch {
                return .object(["ok": .bool(false), "error": .string("\(error)")])
            }
            let timeout = obj["timeout"]?.doubleValue ?? SubscriptionFetcher.defaultTimeoutSec
            var extraHeaders: [(String, String)] = []
            if let hObj = obj["headers"]?.objectValue {
                for (k, v) in hObj.sorted(by: { $0.key < $1.key }) {
                    if let s = v.stringValue {
                        extraHeaders.append((k, s))
                    }
                }
            }
            switch SubscriptionFetcher.fetch(
                urlString: url,
                userAgent: userAgent.headerValue,
                extraHeaders: extraHeaders,
                timeout: timeout,
                runner: runner
            ) {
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
