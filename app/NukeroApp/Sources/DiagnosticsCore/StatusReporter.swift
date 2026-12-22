import CoreRuntime
import Darwin
import Foundation
import NetWatchCore
import SandboxCore
import StateCore
import SysNetCore
import NukeroSchema

/// Result of `nukero status [--json] [--fast]`.
public struct StatusReportOutcome: Equatable, Sendable {
    public let exitCode: Int32
    public let isProtectionOn: Bool
    public let json: JSONValue
    public let humanText: String

    public init(exitCode: Int32, isProtectionOn: Bool, json: JSONValue, humanText: String) {
        self.exitCode = exitCode
        self.isProtectionOn = isProtectionOn
        self.json = json
        self.humanText = humanText
    }
}

/// Security posture & daemon state reporter (`nukero status`).
/// Preserves explicit `null` fields and exact JSON types for the CLI/GUI contract.
public enum StatusReporter {
    /// Per-mirror budget of the exit-IP lookup in a full status (the mirrors run in parallel).
    static let exitIPProbeTimeout: TimeInterval = 4.0

    public typealias PortChecker = (_ host: String, _ port: Int, _ timeout: TimeInterval) -> Bool

    public static func collect(
        fast: Bool = false,
        includeHumanText: Bool = false,
        paths: NukeroPaths = .system,
        runner: CommandRunner = BoundedProcess(),
        prober: BypassProbing? = nil,
        isRoot: Bool = (geteuid() == 0),
        now: TimeInterval = Date().timeIntervalSince1970,
        portChecker: PortChecker = IPProbes.checkPortListening
    ) -> StatusReportOutcome {
        let proxy = SandboxProxy.resolveActiveProxy()
        let engine = UpstreamEngineRegistry.activeEngine(paths: paths)

        let pfInfo: PFStatus
        let xrayProc: EngineProcessSnapshot
        let engineProc: EngineProcessSnapshot
        let sbProc: EngineProcessSnapshot
        let utunInfo: UtunStatusSnapshot
        let netwatchProc: NetWatchProcessSnapshot
        let routingTables: NetworkConflicts.RoutingTableSnapshot
        let dnsConflicts: [String]
        let dnsWarnings: [String]
        let foreignProxies: [String]

        if runner.allowsConcurrentCommands {
            let group = DispatchGroup()
            let queue = DispatchQueue.global(qos: .userInitiated)
            var _pfInfo = PFStatus()
            var _xrayProc = EngineProcessSnapshot()
            var _engineProc = EngineProcessSnapshot()
            var _sbProc = EngineProcessSnapshot()
            var _utunInfo = UtunStatusSnapshot()
            var _netwatchProc = NetWatchProcessSnapshot()
            var _routingTables = NetworkConflicts.RoutingTableSnapshot(inet: nil, inet6: nil)
            var _dnsResult: (conflicts: [String], warnings: [String]) = ([], [])
            var _foreignProxies: [String] = []

            group.enter()
            queue.async { _pfInfo = PFControl.getStatus(paths: paths, runner: runner); group.leave() }
            group.enter()
            queue.async {
                _xrayProc = DaemonStatusReader.getXrayProcessStatus(runner: runner)
                group.leave()
            }
            if engine != .xray {
                group.enter()
                queue.async {
                    _engineProc = UpstreamEngineRegistry.getEngineProcessStatus(engine, paths: paths, runner: runner)
                    group.leave()
                }
            }
            group.enter()
            queue.async { _sbProc = DaemonStatusReader.getSingboxProcessStatus(runner: runner); group.leave() }
            group.enter()
            queue.async { _utunInfo = DaemonStatusReader.getUtunStatus(runner: runner); group.leave() }
            group.enter()
            queue.async { _netwatchProc = DaemonStatusReader.getNetwatchProcessStatus(runner: runner); group.leave() }
            group.enter()
            queue.async { _routingTables = NetworkConflicts.captureRoutingTables(timeout: 1.5, runner: runner); group.leave() }
            group.enter()
            queue.async { _dnsResult = NetworkConflicts.detectForeignDNSResolvers(timeout: 1.5, runner: runner); group.leave() }
            group.enter()
            queue.async { _foreignProxies = NetworkConflicts.detectForeignSystemProxies(timeout: 1.5, runner: runner); group.leave() }

            group.wait()
            pfInfo = _pfInfo
            xrayProc = _xrayProc
            engineProc = (engine == .xray) ? _xrayProc : _engineProc
            sbProc = _sbProc
            utunInfo = _utunInfo
            netwatchProc = _netwatchProc
            routingTables = _routingTables
            dnsConflicts = _dnsResult.conflicts
            dnsWarnings = _dnsResult.warnings
            foreignProxies = _foreignProxies
        } else {
            pfInfo = PFControl.getStatus(paths: paths, runner: runner)
            xrayProc = DaemonStatusReader.getXrayProcessStatus(runner: runner)
            engineProc = (engine == .xray)
                ? xrayProc
                : UpstreamEngineRegistry.getEngineProcessStatus(engine, paths: paths, runner: runner)
            sbProc = DaemonStatusReader.getSingboxProcessStatus(runner: runner)
            utunInfo = DaemonStatusReader.getUtunStatus(runner: runner)
            netwatchProc = DaemonStatusReader.getNetwatchProcessStatus(runner: runner)
            routingTables = NetworkConflicts.captureRoutingTables(timeout: 1.5, runner: runner)
            (dnsConflicts, dnsWarnings) = NetworkConflicts.detectForeignDNSResolvers(timeout: 1.5, runner: runner)
            foreignProxies = NetworkConflicts.detectForeignSystemProxies(timeout: 1.5, runner: runner)
        }

        let pfBlocked = pfInfo.blockedPackets
        var relayIP = RelayEndpointResolver.getActiveRelayIP(paths: paths, prober: prober)
        let pfActive = pfInfo.readable && pfInfo.enabled && pfInfo.mainAnchorLinked && pfInfo.hasGlobalKillswitch
        let utunActive = utunInfo.active && utunInfo.interface == "utun99" && utunInfo.ip == "172.19.0.1"
        let isOn = pfActive && sbProc.running && engineProc.running && utunActive

        var proxyInfo: [String: JSONValue]? = nil
        if isOn && !fast {
            // 4 s: one cold HTTPS request through a distant exit on a mobile uplink regularly
            // needs more than the former 2 s, which left the exit IP blank in the app.
            proxyInfo = IPProbes.querySocks5IP(host: proxy.host, port: proxy.socksPort,
                                               timeout: exitIPProbeTimeout, runner: runner)
            if proxyInfo == nil {
                proxyInfo = IPProbes.queryHttpProxyIP(
                    proxyURL: "http://\(proxy.host):\(proxy.httpPort)",
                    timeout: exitIPProbeTimeout,
                    runner: runner
                )
            }
        }

        // Clash API Secret
        var clashSecret: String? = nil
        let fm = FileManager.default
        if fm.fileExists(atPath: paths.apiSecretPath),
           let raw = try? String(contentsOfFile: paths.apiSecretPath, encoding: .utf8) {
            let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
            if !trimmed.isEmpty { clashSecret = trimmed }
        }
        if clashSecret == nil,
           fm.fileExists(atPath: paths.singboxConfPath),
           let data = try? Data(contentsOf: URL(fileURLWithPath: paths.singboxConfPath)),
           let parsed = try? JSONValue.parse(data: data),
           let secretVal = parsed["experimental"]?["clash_api"]?["secret"]?.stringValue,
           !secretVal.isEmpty {
            clashSecret = secretVal
        }
        if clashSecret == nil && isRoot {
            let generated = ApiSecretStore.getOrCreate(paths: paths)
            if !generated.isEmpty { clashSecret = generated }
        }

        let exitIP: String? = proxyInfo?["ip"]?.stringValue
        var exitLoc: String? = nil
        if let proxyInfo {
            let city = proxyInfo["city"]?.stringValue ?? ""
            let country = proxyInfo["country"]?.stringValue ?? ""
            let org = proxyInfo["org"]?.stringValue ?? ""
            exitLoc = city.isEmpty ? "\(country) (\(org))" : "\(city), \(country) (\(org))"
        }

        let pauseTs = PauseStateStore.readPauseUntil(paths: paths)
        let pauseToken = PauseStateStore.readPauseToken(paths: paths)
        let activePauseUntil: Int? = (!isOn && pauseTs != nil && Double(pauseTs ?? 0) > now) ? pauseTs : nil
        let captivePauseActive = (!isOn) && (pauseToken != nil || activePauseUntil != nil)
        let coresAlive = sbProc.running && engineProc.running

        let conflictingTunnels = NetworkConflicts.detectConflictingVPNTunnels(timeout: 1.5, runner: runner, snapshot: routingTables)
        let networkWarnings = NetworkConflicts.detectIPv6OnlyNetwork(timeout: 1.5, runner: runner, snapshot: routingTables)

        var needsReconnect = fm.fileExists(atPath: paths.needsReconnectPath)
        var activeServerId: String? = nil
        var activeServerName: String? = nil
        if fm.fileExists(atPath: paths.serversFilePath),
           let data = try? Data(contentsOf: URL(fileURLWithPath: paths.serversFilePath)),
           let parsed = try? JSONValue.parse(data: data),
           let store = parsed.objectValue {
            needsReconnect = needsReconnect || store["pendingConfigRevision"]?.stringValue != nil
            if let actId = store["activeId"]?.stringValue {
                activeServerId = actId
                if let srv = RelayEndpointResolver.findServerById(store: store, serverId: actId) {
                    activeServerName = srv["name"]?.stringValue
                }
            }
        }
        if (activeServerId == nil || activeServerId?.isEmpty == true),
           fm.fileExists(atPath: paths.activeServerMetaPath),
           let data = try? Data(contentsOf: URL(fileURLWithPath: paths.activeServerMetaPath)),
           let parsed = try? JSONValue.parse(data: data),
           let meta = parsed.objectValue {
            activeServerId = meta["activeServerId"]?.stringValue
            activeServerName = meta["activeServerName"]?.stringValue
            if relayIP.isEmpty, let metaRelay = meta["relayIp"]?.stringValue, !metaRelay.isEmpty {
                relayIP = metaRelay
            }
        }

        let upstream = UpstreamEngineRegistry.upstreamStatus(
            engine: engine,
            proc: engineProc,
            paths: paths,
            now: now,
            runner: runner
        )
        let upstreamJSON: JSONValue = .object([
            "engine": .string(upstream.engine),
            "running": .bool(upstream.running),
            "pid": upstream.pid.map { .int(Int64($0)) } ?? .null,
            "user": upstream.user.map(JSONValue.string) ?? .null,
            "gid": upstream.gid.map(JSONValue.string) ?? .null,
            "lastHandshakeAgeSec": upstream.lastHandshakeAgeSec.map { .int(Int64($0)) } ?? .null,
        ])

        let statusJSON: JSONValue = .object([
            "isProtectionOn": .bool(isOn),
            "pfActive": .bool(pfActive),
            "utunActive": .bool(utunActive),
            "coresAlive": .bool(coresAlive),
            "netwatchActive": .bool(netwatchProc.running),
            "captivePauseActive": .bool(captivePauseActive),
            "pfReadable": .bool(pfInfo.readable),
            "pfEnabled": .bool(pfInfo.enabled),
            "pfRulesCount": .int(Int64(pfInfo.rulesCount)),
            "pfBlockedPackets": .int(Int64(pfBlocked)),
            "xrayRunning": .object([
                "running": .bool(xrayProc.running),
                "pid": xrayProc.pid.map { .int(Int64($0)) } ?? .null,
                "gid": xrayProc.group.map(JSONValue.string) ?? .null,
                "user": xrayProc.user.map(JSONValue.string) ?? .null,
            ]),
            "upstream": upstreamJSON,
            "singboxRunning": .object([
                "running": .bool(sbProc.running),
                "pid": sbProc.pid.map { .int(Int64($0)) } ?? .null,
                "gid": sbProc.gid.map { .int(Int64($0)) } ?? .null,
                "user": sbProc.user.map(JSONValue.string) ?? .null,
            ]),
            "utunInterface": utunInfo.active ? (utunInfo.interface.map(JSONValue.string) ?? .null) : .null,
            "conflictingTunnels": .array(conflictingTunnels.map(JSONValue.string)),
            "foreignSystemProxies": .array(foreignProxies.map(JSONValue.string)),
            "conflictingDns": .array(dnsConflicts.map(JSONValue.string)),
            "dnsWarnings": .array(dnsWarnings.map(JSONValue.string)),
            "networkWarnings": .array(networkWarnings.map(JSONValue.string)),
            "exitIp": exitIP.map(JSONValue.string) ?? .null,
            "exitLocation": exitLoc.map(JSONValue.string) ?? .null,
            "relayIp": .string(relayIP),
            "activeServerId": activeServerId.map(JSONValue.string) ?? .null,
            "activeServerName": activeServerName.map(JSONValue.string) ?? .null,
            "clashApiUrl": .string("\(NukeroConstants.loopbackHost):\(NukeroConstants.clashApiPort)"),
            "clashApiSecret": clashSecret.map(JSONValue.string) ?? .null,
            "pauseUntil": activePauseUntil.map { .int(Int64($0)) } ?? .null,
            "failover": FailoverSettings.statusBlock(paths: paths),
            "needsReconnect": .bool(needsReconnect),
        ])

        var human = ""
        if includeHumanText {
            human = formatHumanText(
                proxy: proxy,
                pfInfo: pfInfo,
                engine: engine,
                engineProc: engineProc,
                sbProc: sbProc,
                utunInfo: utunInfo,
                proxyInfo: proxyInfo,
                isOn: isOn,
                paths: paths,
                runner: runner,
                prober: prober,
                portChecker: portChecker
            )
        }

        return StatusReportOutcome(
            exitCode: isOn ? 0 : 1,
            isProtectionOn: isOn,
            json: statusJSON,
            humanText: human
        )
    }

    private static func formatHumanText(
        proxy: ActiveProxyEndpoint,
        pfInfo: PFStatus,
        engine: UpstreamEngineKind,
        engineProc: EngineProcessSnapshot,
        sbProc: EngineProcessSnapshot,
        utunInfo: UtunStatusSnapshot,
        proxyInfo: [String: JSONValue]?,
        isOn: Bool,
        paths: NukeroPaths,
        runner: CommandRunner,
        prober: BypassProbing?,
        portChecker: PortChecker
    ) -> String {
        var lines: [String] = []
        lines.append("")
        lines.append("=== 🛡️  Nukero Unified System Security Posture ===")
        lines.append("")

        // 1. Physical Interface Check
        lines.append("[1] Physical Network Interface (en0):")
        // No automatic outside request: the real address is shown only if the user has explicitly
        // obtained a (still valid) reference with `nukero reference acquire --yes`.
        if let ip = ReferenceIPStore.currentIP(paths: paths, runner: runner) {
            lines.append("    • Physical IP:    \(ip) (reference obtained on request, valid for this network only)")
        } else {
            lines.append("    • Physical IP:    not obtained (no automatic query; run 'nukero reference acquire --yes' to compare egress)")
        }

        // 2. Upstream engine daemon
        let spec = UpstreamEngineRegistry.spec(for: engine, paths: paths)
        lines.append("")
        lines.append("[2] Dedicated Headless \(spec.title) Daemon (GID 889):")
        let socksUp = portChecker(proxy.host, proxy.socksPort, 0.5)
        let httpUp = portChecker(proxy.host, proxy.httpPort, 0.5)
        if engineProc.running {
            let rootWarn = engineProc.isRoot ? "(CRITICAL: RUNNING AS ROOT!)" : "(Unprivileged User)"
            lines.append("    • Process:        RUNNING (PID \(engineProc.pid.map(String.init) ?? "None"), User: \(engineProc.user ?? "None"), Group: \(engineProc.group ?? "None")) \(rootWarn)")
        } else {
            lines.append("    • Process:        NOT ACTIVE (Run 'nukero on' or launchdaemon \(spec.label))")
        }
        lines.append("    • SOCKS5 Listener (127.0.0.1:\(proxy.socksPort)): \(socksUp ? "LISTENING" : "DOWN")")
        lines.append("    • HTTP Listener   (127.0.0.1:\(proxy.httpPort)): \(httpUp ? "LISTENING" : "DOWN")")

        // 3. sing-box TUN Daemon
        lines.append("")
        lines.append("[3] Headless sing-box TUN Daemon (GID 890):")
        if sbProc.running {
            lines.append("    • Process:        RUNNING (PID \(sbProc.pid.map(String.init) ?? "None"), User: \(sbProc.user ?? "None"), Group: \(sbProc.group ?? "None"))")
        } else {
            lines.append("    • Process:        NOT ACTIVE (Run 'nukero on' or launchdaemon com.nukero.singbox)")
        }
        if utunInfo.active {
            lines.append("    • TUN Interface:  ACTIVE (\(utunInfo.interface ?? "utun99") -> \(utunInfo.ip ?? ""))")
        } else {
            lines.append("    • TUN Interface:  STANDBY (utun not active)")
        }
        lines.append("    • DNS Strategy:   Hijack-DNS + Remote DoH 1.1.1.1 (IPv4-Only, Direct DoT 77.88.8.8)")
        let clashUp = portChecker(NukeroConstants.loopbackHost, NukeroConstants.clashApiPort, 0.5)
        lines.append("    • Clash API:      127.0.0.1:9090 (\(clashUp ? "Protected" : "Inactive"))")

        // 4. Tunnel egress
        lines.append("")
        lines.append("[4] Tunnel Egress & Leak Verification:")
        if let proxyInfo {
            let pIP = proxyInfo["ip"]?.stringValue ?? "Unknown"
            let pCountry = proxyInfo["country"]?.stringValue ?? "Unknown"
            let pOrg = proxyInfo["org"]?.stringValue ?? "Unknown"
            let pCity = proxyInfo["city"]?.stringValue ?? "Unknown"
            let isSafe = !["RU", "BY", "IR", "KP"].contains(pCountry)
            lines.append("    • Egress Exit IP: \(pIP)")
            lines.append("    • Egress Location:\(pCity), \(pCountry) (\(pOrg))")
            lines.append("    • Tunnel Safety:  \(isSafe ? "SECURE (Non-RU Exit)" : "LEAK / RU EXIT!")")
        } else {
            lines.append("    • Egress Exit:    Standby (Connecting upstream...)")
        }

        // 5. Packet Filter
        lines.append("")
        lines.append("[5] Packet Filter (PF) System-Wide Fail-Closed Killswitch:")
        lines.append("    • PF Subsystem:   \(pfInfo.enabled ? "ENABLED" : "DISABLED")")
        lines.append("    • Main /etc/pf.conf: \(pfInfo.mainAnchorLinked ? "LINKED (anchor \"nukero\" active)" : "NOT LINKED (Run sudo ./install.sh)")")
        lines.append("    • Anchor nukero:\(pfInfo.anchorLoaded ? " LOADED (\(pfInfo.rulesCount) rules)" : " EMPTY / NOT LOADED")")
        lines.append("    • Group Isolation: \((pfInfo.hasGroup889 && pfInfo.hasGroup890) ? "ACTIVE (GID 889 \(spec.title) + GID 890 singbox)" : "PARTIAL / INCOMPLETE")")
        lines.append("    • Fail-Closed:    \(pfInfo.hasGlobalKillswitch ? "ACTIVE (Physical egress blocked for non-tunnel apps)" : "STANDBY")")
        lines.append("    • Blocked Leaks:  \(pfInfo.blockedPackets) packets blocked")
        if !pfInfo.exitTableIps.isEmpty {
            lines.append("    • Relay IP Table: \(pfInfo.exitTableIps.joined(separator: ", "))")
        }

        lines.append("")
        lines.append("--- Overall Protection Verdict ---")
        if isOn {
            lines.append("🛡️  FAIL-CLOSED HEADLESS TUN PROTECTION ACTIVE: All traffic is strictly guarded.")
        } else if !sbProc.running && !pfInfo.anchorLoaded {
            lines.append("⚠️  Nukero is OFF: Protection is disarmed. Run 'nukero on' to enable.")
        } else {
            lines.append("⚠️  PARTIAL PROTECTION: Ensure both daemons are running and PF is armed.")
            lines.append("    Run 'nukero on'")
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }
}
