import CoreRuntime
import Darwin
import Foundation
import NukeroSchema

/// Abstraction for tunnel-bypassing DNS, interface, and server probes.
public protocol BypassProbing: Sendable {
    func resolveHostIPv4(_ host: String) -> [String]
    func physicalDefaultInterface() -> String?
    func resolveIPv4DirectViaGID890(
        hostname: String,
        dnsServers: [String],
        timeout: TimeInterval
    ) -> [String]
    /// `settings` picks the URL-test target and per-attempt timeout (owner's choice, ADR-free:
    /// a closed list); nil keeps the built-in gstatic target and `XrayURLProber.defaultProbeTimeout`.
    func pingServersViaGID890(
        servers: [[String: JSONValue]],
        timeout: TimeInterval,
        settings: PingSettings?
    ) -> [ProbeServerResult]
    /// The single fetch entry point. Conformers MUST forward `extraHeaders` (e.g. opt-in `X-HWID`)
    /// to the request; the header-less overload below is a convenience that always routes here.
    func fetchSubscriptionViaUnprivilegedWorker(
        url: String,
        userAgent: SubscriptionUserAgent,
        extraHeaders: [(String, String)],
        timeout: TimeInterval
    ) -> Result<SubscriptionFetchResult, Error>
}

extension BypassProbing {
    public func resolveIPv4DirectViaGID890(
        hostname: String,
        dnsServers: [String] = ProbeWorker.defaultDNSServers,
        timeout: TimeInterval = 2.5
    ) -> [String] {
        resolveHostIPv4(hostname)
    }

    public func pingServersViaGID890(
        servers: [[String: JSONValue]],
        timeout: TimeInterval = 2.0,
        settings: PingSettings?
    ) -> [ProbeServerResult] {
        []
    }

    public func pingServersViaGID890(
        servers: [[String: JSONValue]],
        timeout: TimeInterval = 2.0
    ) -> [ProbeServerResult] {
        pingServersViaGID890(servers: servers, timeout: timeout, settings: nil)
    }

    /// Header-less convenience; never a separate code path, so headers can't be dropped by dispatch.
    public func fetchSubscriptionViaUnprivilegedWorker(
        url: String,
        timeout: TimeInterval = SubscriptionFetcher.defaultTimeoutSec
    ) -> Result<SubscriptionFetchResult, Error> {
        fetchSubscriptionViaUnprivilegedWorker(url: url, userAgent: .default, extraHeaders: [], timeout: timeout)
    }

    /// Default-User-Agent convenience; routes to the single requirement.
    public func fetchSubscriptionViaUnprivilegedWorker(
        url: String,
        extraHeaders: [(String, String)],
        timeout: TimeInterval = SubscriptionFetcher.defaultTimeoutSec
    ) -> Result<SubscriptionFetchResult, Error> {
        fetchSubscriptionViaUnprivilegedWorker(url: url, userAgent: .default, extraHeaders: extraHeaders, timeout: timeout)
    }

    /// Default for in-process conformers (tests, fallback): fetches directly, headers included.
    public func fetchSubscriptionViaUnprivilegedWorker(
        url: String,
        userAgent: SubscriptionUserAgent,
        extraHeaders: [(String, String)],
        timeout: TimeInterval = SubscriptionFetcher.defaultTimeoutSec
    ) -> Result<SubscriptionFetchResult, Error> {
        SubscriptionFetcher.fetch(
            urlString: url,
            userAgent: userAgent.headerValue,
            extraHeaders: extraHeaders,
            timeout: timeout
        )
    }
}

/// Client for the GID 890 privilege-dropped bypass probe worker (`nukero-gid890-exec` -> `nukero-probe`).
///
/// When running as root (`geteuid() == 0`), invokes `paths.gid890ExecBin` which drops to
/// GID 890 + UID `nobody` before execing `nukero-probe`. When running unprivileged (e.g. in
/// unit tests), invokes `paths.probeBin` directly with the exact same JSON stdin/stdout contract.
public struct BypassProbeClient: BypassProbing, Sendable {
    public let paths: NukeroPaths
    public let runner: CommandRunner
    public let workerTimeout: TimeInterval

    public init(
        paths: NukeroPaths = .system,
        runner: CommandRunner = BoundedProcess(),
        workerTimeout: TimeInterval = 10.0
    ) {
        self.paths = paths
        self.runner = runner
        self.workerTimeout = workerTimeout
    }

    /// Detect active physical IPv4 default interface (excluding `utun`/`lo`/etc.).
    public func physicalDefaultInterface() -> String? {
        PhysicalInterface.detectDefaultInterface(runner: runner)
    }

    /// Resolve host to unique IPv4 addresses via literal check or `getaddrinfo` (matches `resolve_host_ipv4`).
    public func resolveHostIPv4(_ host: String) -> [String] {
        let trimmed = host.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return [] }
        if Self.isIPv4Literal(trimmed) {
            return [trimmed]
        }

        var hints = addrinfo()
        hints.ai_family = AF_INET
        hints.ai_socktype = SOCK_STREAM
        var res: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(trimmed, nil, &hints, &res) == 0, let first = res else {
            return []
        }
        defer { freeaddrinfo(first) }

        var ips: [String] = []
        var cursor: UnsafeMutablePointer<addrinfo>? = first
        while let current = cursor {
            if let sa = current.pointee.ai_addr {
                var hostBuf = [CChar](repeating: 0, count: Int(NI_MAXHOST))
                if getnameinfo(sa, current.pointee.ai_addrlen, &hostBuf, socklen_t(hostBuf.count), nil, 0, NI_NUMERICHOST) == 0 {
                    let ip = String(cString: hostBuf)
                    if !ips.contains(ip) {
                        ips.append(ip)
                    }
                }
            }
            cursor = current.pointee.ai_next
        }
        return ips
    }

    /// Resolve hostname A records via direct UDP DNS (1.1.1.1 / 8.8.8.8) inside the GID 890 worker.
    public func resolveIPv4DirectViaGID890(
        hostname: String,
        dnsServers: [String] = ProbeWorker.defaultDNSServers,
        timeout: TimeInterval = 2.5
    ) -> [String] {
        let host = hostname.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else { return [] }
        if Self.isIPv4Literal(host) {
            return [host]
        }

        let iface = physicalDefaultInterface()
        let ifIndex = PhysicalInterface.interfaceIndex(for: iface)

        var req: [String: JSONValue] = [
            "op": .string("dnsLookup"),
            "host": .string(host),
            "dnsServers": .array(dnsServers.map(JSONValue.string)),
            "timeout": .double(timeout),
        ]
        if let ifIndex {
            req["ifIndex"] = .int(Int64(ifIndex))
        }

        guard let resp = invokeWorker(request: .object(req), timeout: max(workerTimeout, timeout * Double(max(1, dnsServers.count)) + 2.0)),
              resp["ok"]?.boolValue == true,
              let ips = resp["ips"]?.arrayValue else {
            return []
        }
        return ips.compactMap { $0.stringValue }
    }

    /// Probe all servers concurrently via direct physical interface (`IP_BOUND_IF`) inside the GID 890 worker.
    public func pingServersViaGID890(
        servers: [[String: JSONValue]],
        timeout: TimeInterval = 2.0,
        settings: PingSettings?
    ) -> [ProbeServerResult] {
        guard !servers.isEmpty else { return [] }
        let urlTestTimeout = settings.map { TimeInterval($0.timeoutSec) } ?? ProbeWorker.defaultURLTestTimeoutSec
        let probeURL = settings?.target.url ?? XrayURLProber.defaultProbeURL

        let iface = physicalDefaultInterface()
        let ifIndex = PhysicalInterface.interfaceIndex(for: iface)

        let prepared: [ProbeServerInput] = servers.map { srv in
            let xrayOuts = srv["xrayProbeOutbounds"]?.arrayValue?.compactMap { $0.objectValue }
            return ProbeServerInput(
                id: srv["id"]?.stringValue ?? "",
                name: srv["name"]?.stringValue ?? "Unnamed",
                host: srv["host"]?.stringValue ?? "",
                port: srv["port"]?.intValue ?? 443,
                ip: Self.resolveServerProbeIP(srv),
                awgProbeConfig: srv["awgProbeConfig"]?.objectValue,
                xrayProbeOutbounds: (xrayOuts?.isEmpty == false) ? xrayOuts : nil,
                useLocalProxyPort: srv["useLocalProxyPort"]?.intValue
            )
        }

        var req: [String: JSONValue] = [
            "op": .string("probeServers"),
            "servers": .array(prepared.map { $0.toJSONValue() }),
            "timeout": .double(timeout),
            "awgBin": .string(paths.awgBin),
            "awgTimeout": .double(ProbeWorker.defaultAWGTimeoutSec),
            "xrayBin": .string(paths.xrayBin),
            "urlTestTimeout": .double(urlTestTimeout),
            "probeURL": .string(probeURL),
        ]
        if let iface {
            req["iface"] = .string(iface)
        }
        if let ifIndex {
            req["ifIndex"] = .int(Int64(ifIndex))
        }

        let xrayCount = prepared.filter { $0.xrayProbeOutbounds != nil }.count
        let scaledTimeout = max(workerTimeout, PingSettings.workerBudget(urlTestTimeout: urlTestTimeout, xrayServers: xrayCount))

        guard let resp = invokeWorker(request: .object(req), timeout: scaledTimeout),
              resp["ok"]?.boolValue == true,
              let rawResults = resp["results"]?.arrayValue else {
            return []
        }
        return rawResults.compactMap(ProbeServerResult.fromJSONValue)
    }

    /// The IPv4 address an external service sees on the physical interface. Explicit user action only:
    /// the real address leaves the Mac. Runs in the GID 890 worker with `IP_BOUND_IF` semantics.
    public func fetchPhysicalEgressIP(timeout: TimeInterval = 8.0) -> Result<String, EgressFailure> {
        guard let iface = physicalDefaultInterface() else { return .failure(.interface) }
        let req: JSONValue = .object([
            "op": .string("physicalEgressIP"),
            "iface": .string(iface),
            "timeout": .double(timeout),
        ])
        guard let resp = invokeWorker(request: req, timeout: timeout + 6.0) else { return .failure(.worker) }
        if resp["ok"]?.boolValue == true, let ip = resp["ip"]?.stringValue { return .success(ip) }
        return .failure(resp["stage"]?.stringValue.flatMap(EgressFailure.init(rawValue:)) ?? .worker)
    }

    /// Return cached `resolvedIps` or literal IPv4 host without any blocking DNS call; else `nil`.
    public static func resolveServerProbeIP(_ server: [String: JSONValue]) -> String? {
        if let resolved = server["resolvedIps"]?.arrayValue {
            for candidate in resolved {
                if let str = candidate.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !str.isEmpty,
                   isIPv4Literal(str) {
                    return str
                }
            }
        }
        let host = (server["host"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if !host.isEmpty && isIPv4Literal(host) {
            return host
        }
        return nil
    }

    public static func isIPv4Literal(_ value: String) -> Bool {
        var addr = in_addr()
        return inet_pton(AF_INET, value, &addr) == 1
    }

    /// Fetches a subscription URL inside the unprivileged `nobody` worker (`--no-bypass`, NO GID 890),
    /// so traffic routes through `utun99` when VPN is ON and root never performs untrusted HTTP.
    public func fetchSubscriptionViaUnprivilegedWorker(
        url: String,
        userAgent: SubscriptionUserAgent,
        extraHeaders: [(String, String)],
        timeout: TimeInterval = SubscriptionFetcher.defaultTimeoutSec
    ) -> Result<SubscriptionFetchResult, Error> {
        var reqObj: [String: JSONValue] = [
            "op": .string("fetchSubscription"),
            "url": .string(url),
            "userAgent": .string(userAgent.rawValue),
            "timeout": .double(timeout),
        ]
        if !extraHeaders.isEmpty {
            var hObj: [String: JSONValue] = [:]
            for (k, v) in extraHeaders {
                hObj[k] = .string(v)
            }
            reqObj["headers"] = .object(hObj)
        }
        let req: JSONValue = .object(reqObj)
        guard let resp = invokeWorker(request: req, timeout: timeout + 4.0, noBypass: true) else {
            let host = URL(string: url)?.host ?? "subscription"
            return .failure(NSError(
                domain: "Nukero.Subscription",
                code: 500,
                userInfo: [NSLocalizedDescriptionKey: "Subscription worker failed for \(host)"]
            ))
        }
        guard resp["ok"]?.boolValue == true,
              let body = resp["body"]?.stringValue else {
            let msg = resp["error"]?.stringValue ?? "Subscription fetch failed"
            return .failure(NSError(
                domain: "Nukero.Subscription",
                code: 502,
                userInfo: [NSLocalizedDescriptionKey: SecretRedactor.redact(msg)]
            ))
        }
        let statusCode = resp["statusCode"]?.intValue ?? 200
        var headers: [String: String] = [:]
        if let rawHeaders = resp["headers"]?.objectValue {
            for (k, v) in rawHeaders {
                if let s = v.stringValue { headers[k.lowercased()] = s }
            }
        }
        return .success(SubscriptionFetchResult(statusCode: statusCode, headers: headers, body: body))
    }

    private func invokeWorker(request: JSONValue, timeout: TimeInterval, noBypass: Bool = false) -> [String: JSONValue]? {
        guard let payload = try? request.encodeData() else { return nil }
        let isRoot = (geteuid() == 0)
        let workerBin = isRoot ? paths.gid890ExecBin : paths.probeBin
        let workerArgs = (isRoot && noBypass) ? ["--no-bypass"] : []
        let out = runner.run(workerBin, workerArgs, stdin: payload, timeout: timeout)
        let trimmed = out.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty,
              let lastLine = trimmed.components(separatedBy: .newlines).last(where: { !$0.trimmingCharacters(in: .whitespaces).isEmpty }),
              let parsed = try? JSONValue.parse(string: lastLine),
              let obj = parsed.objectValue else {
            return nil
        }
        if !out.succeeded && obj["ok"] == nil {
            return nil
        }
        return obj
    }
}
