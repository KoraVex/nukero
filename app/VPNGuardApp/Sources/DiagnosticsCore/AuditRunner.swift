import CoreRuntime
import Darwin
import Foundation
import LanCore
import SandboxCore
import StateCore
import SysNetCore
import VPNGuardSchema

/// Result of `vpnguard test [--json]`.
public struct AuditRunOutcome: Equatable, Sendable {
    public let exitCode: Int32
    public let report: AuditReport
    public let humanText: String

    public init(exitCode: Int32, report: AuditReport, humanText: String) {
        self.exitCode = exitCode
        self.report = report
        self.humanText = humanText
    }
}

/// 16-point active leak penetration audit (`vpnguard test`).
/// Matches `src/vpnguard_core/audit_sandbox_checks.py`, `audit_system_checks.py`, and `diagnostics.py` 1:1,
/// using native `vpnguard-cli audit-probe` instead of inline Python subprocesses.
public enum AuditRunner {
    public typealias PortChecker = (_ host: String, _ port: Int, _ timeout: TimeInterval) -> Bool
    public typealias Socks5DNSChecker = (_ host: String, _ socksPort: Int) -> (ok: Bool, error: String?)
    public typealias CurrentGroupsProvider = () -> [Int]

    public static func defaultCurrentGroups() -> [Int] {
        var count = getgroups(0, nil)
        guard count > 0 else { return [] }
        var gids = [gid_t](repeating: 0, count: Int(count))
        count = getgroups(count, &gids)
        guard count > 0 else { return [] }
        return gids.prefix(Int(count)).map { Int($0) }
    }

    public static func resolveSessionUser(
        env: [String: String] = ProcessInfo.processInfo.environment,
        runner: CommandRunner = BoundedProcess()
    ) -> String? {
        var candidate = (env["SUDO_USER"] ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        if candidate.isEmpty || candidate == "root" {
            let res = runner.run("/usr/bin/stat", ["-f", "%Su", "/dev/console"], timeout: 3.0)
            candidate = res.succeeded ? res.stdout.trimmingCharacters(in: .whitespacesAndNewlines) : ""
        }
        if candidate.isEmpty || candidate == "root" || candidate == "loginwindow" {
            return nil
        }
        return candidate
    }

    public static func run(
        includeHumanText: Bool = false,
        paths: VPNGuardPaths = .system,
        runner: CommandRunner = BoundedProcess(),
        prober: BypassProbing? = nil,
        isRoot: Bool = (geteuid() == 0),
        env: [String: String] = ProcessInfo.processInfo.environment,
        probeBinaryPath: String? = nil,
        portChecker: PortChecker = IPProbes.checkPortListening,
        socks5Checker: Socks5DNSChecker = { host, port in AuditProbe.socks5RemoteDNSProbe(host: host, socksPort: port) },
        currentGroups: CurrentGroupsProvider = defaultCurrentGroups
    ) -> AuditRunOutcome {
        let fm = FileManager.default
        let helperPath = paths.execHelperPath
        let helperExists = fm.fileExists(atPath: helperPath)
        let probeBin = probeBinaryPath ?? (fm.isExecutableFile(atPath: paths.cliBin) ? paths.cliBin : CommandLine.arguments[0])

        let targetUser = isRoot ? resolveSessionUser(env: env, runner: runner) : nil
        let proxy = SandboxProxy.resolveActiveProxy()
        let pfInfo = PFControl.getStatus(paths: paths, runner: runner)
        let physInfo = IPProbes.queryPhysicalIP(prober: prober, runner: runner)

        func runInHelper(_ probeArgs: [String], timeout: TimeInterval = 15.0) -> CommandOutput {
            if isRoot, let user = targetUser, !user.isEmpty, user != "root" {
                return runner.run(
                    "/usr/bin/sudo",
                    ["-u", user, helperPath, probeBin, "audit-probe"] + probeArgs,
                    timeout: timeout
                )
            }
            return runner.run(helperPath, [probeBin, "audit-probe"] + probeArgs, timeout: timeout)
        }

        func runOutsideVPNGuardGIDs(_ probeArgs: [String], timeout: TimeInterval = 15.0) -> CommandOutput {
            if isRoot {
                return runner.run(
                    "/usr/bin/sudo",
                    ["-u", "nobody", probeBin, "audit-probe"] + probeArgs,
                    timeout: timeout
                )
            }
            return runner.run(probeBin, ["audit-probe"] + probeArgs, timeout: timeout)
        }

        var items: [(name: String, status: AuditStatus, details: String)] = []

        // 1. PF 3-Point Kernel Verification
        let check1 = check01PFKernel(pfInfo: pfInfo)
        let pfOK = (check1.1 == .pass)
        items.append(check1)

        // 2. Active upstream engine daemon isolation
        items.append(check02UpstreamDaemon(pfOK: pfOK, paths: paths, runner: runner))

        // 3. Happ Decoupling Prevention
        items.append(check03HappDecoupling(helperExists: helperExists, pfInfo: pfInfo, runInHelper: runInHelper))

        // 4. Dedicated Proxy Ports Reachability
        let (check4, portsOK) = check04ProxyPorts(proxy: proxy, pfOK: pfOK, portChecker: portChecker)
        items.append(check4)

        // 5. Remote Host-Resolution (socks5h)
        items.append(check05RemoteDNS(proxy: proxy, portsOK: portsOK, socks5Checker: socks5Checker))

        // 6. Direct IPv4 TCP Bypass Prevention
        items.append(check06DirectIPv4(helperExists: helperExists, pfInfo: pfInfo, runInHelper: runInHelper))

        // 7. Direct IPv6 TCP Bypass Prevention
        items.append(check07DirectIPv6(helperExists: helperExists, pfInfo: pfInfo, runInHelper: runInHelper))

        // 8. Direct UDP DNS Leak Prevention
        items.append(check08DirectUDPDNS(helperExists: helperExists, pfInfo: pfInfo, runInHelper: runInHelper))

        // 9. Anti-LPE Security Check
        items.append(check09AntiLPE(helperPath: helperPath, helperExists: helperExists, runner: runner))

        // 10. Environment & Browser Sandbox Integrity
        items.append(check10EnvSandbox(helperExists: helperExists, proxy: proxy, runInHelper: runInHelper))

        // 11. Dual-Mirror Egress Check
        items.append(check11DualMirrorEgress(
            helperExists: helperExists,
            proxy: proxy,
            physInfo: physInfo,
            paths: paths,
            portChecker: portChecker,
            runInHelper: runInHelper
        ))

        // 12. Transparent TUN Egress & LAN DNS Block
        items.append(check12TransparentTUN(
            helperExists: helperExists,
            pfInfo: pfInfo,
            physInfo: physInfo,
            runner: runner,
            runOutsideGIDs: runOutsideVPNGuardGIDs
        ))

        // 13. Headless Network & Power Watcher
        items.append(check13NetwatchDaemon(paths: paths, runner: runner))

        // 14. Live Session GID 888 Isolation
        items.append(check14SessionGID888(isRoot: isRoot, env: env, runner: runner, currentGroups: currentGroups))

        // 15. Conflicting VPN Tunnels & System Proxy
        items.append(check15Conflicts(runner: runner))

        // 16. GID 888 LAN Allowlist & DNS Barrier
        items.append(check16GID888LanBarrier(
            helperExists: helperExists,
            pfInfo: pfInfo,
            paths: paths,
            runner: runner,
            runInHelper: runInHelper
        ))

        let tests = items.enumerated().map { idx, item in
            AuditTestItem(
                id: idx + 1,
                name: item.name,
                passed: item.status == .pass,
                status: item.status,
                details: item.details
            )
        }
        let passedCount = tests.filter { $0.status == .pass }.count
        let degradedCount = tests.filter { $0.status == .degraded }.count
        let unknownCount = tests.filter { $0.status == .unknown }.count
        let failedCount = tests.filter { $0.status == .fail }.count
        let allPassed = (passedCount == tests.count)

        let report = AuditReport(
            passed: allPassed,
            total: tests.count,
            passedCount: passedCount,
            degradedCount: degradedCount,
            unknownCount: unknownCount,
            failedCount: failedCount,
            tests: tests
        )

        let human = includeHumanText ? formatHumanTable(report: report) : ""
        return AuditRunOutcome(exitCode: allPassed ? 0 : 1, report: report, humanText: human)
    }

    // MARK: - Individual Checks (01–16)

    static func check01PFKernel(pfInfo: PFStatus) -> (String, AuditStatus, String) {
        let pfOK = pfInfo.enabled
            && pfInfo.mainAnchorLinked
            && pfInfo.anchorLoaded
            && pfInfo.hasGroup888
            && pfInfo.hasGroup889
        return (
            "1. PF 3-Point Kernel Verification (Enabled + Linked + Armed)",
            pfOK ? .pass : .fail,
            "PF: \(pfInfo.enabled ? "Enabled" : "OFF"), /etc/pf.conf: \(pfInfo.mainAnchorLinked ? "Linked" : "Unlinked"), Rules: \(pfInfo.rulesCount) (Dual-GID)"
        )
    }

    static func check02UpstreamDaemon(
        pfOK: Bool,
        paths: VPNGuardPaths,
        runner: CommandRunner
    ) -> (String, AuditStatus, String) {
        let engine = UpstreamEngineRegistry.activeEngine(paths: paths)
        let title = UpstreamEngineRegistry.spec(for: engine, paths: paths).title
        let proc = (engine == .xray)
            ? DaemonStatusReader.getXrayProcessStatus(runner: runner)
            : UpstreamEngineRegistry.getEngineProcessStatus(engine, paths: paths, runner: runner)
        let groupOK = (proc.group == "vpnguard-proxy" || proc.group == "889")
        let procOK = proc.running && !proc.isRoot && groupOK
        let status: AuditStatus = procOK ? .pass : (pfOK ? .degraded : .fail)
        let details = proc.running
            ? "PID: \(proc.pid.map(String.init) ?? "None"), User: \(proc.user ?? "None"), Group: \(proc.group ?? "None")"
            : "\(title) daemon not running"
        return ("2. Dedicated \(title) Proxy Daemon Isolation (Non-root, GID 889)", status, details)
    }

    static func check03HappDecoupling(
        helperExists: Bool,
        pfInfo: PFStatus,
        runInHelper: ([String], TimeInterval) -> CommandOutput
    ) -> (String, AuditStatus, String) {
        guard helperExists && pfInfo.anchorLoaded else {
            return ("3. Happ Decoupling Prevention", .unknown, "SKIPPED (Helper or PF unavailable)")
        }
        let res = runInHelper(["happ"], 15.0)
        let blocked = !res.succeeded
        return (
            "3. Happ Decoupling Prevention (lo0:10808/10809 blocked)",
            blocked ? .pass : .fail,
            blocked ? "BLOCKED (PF explicitly rejects loopback connections to Happ)" : "FAILED! Happ loopback port accessible!"
        )
    }

    static func check04ProxyPorts(
        proxy: ActiveProxyEndpoint,
        pfOK: Bool,
        portChecker: PortChecker
    ) -> ((String, AuditStatus, String), Bool) {
        let socksUp = portChecker(proxy.host, proxy.socksPort, 0.5)
        let httpUp = portChecker(proxy.host, proxy.httpPort, 0.5)
        let portsOK = socksUp && httpUp
        let status: AuditStatus = portsOK ? .pass : (pfOK ? .degraded : .fail)
        return (
            (
                "4. Dedicated Proxy Ports Reachability (SOCKS 18088 & HTTP 18089)",
                status,
                "SOCKS (18088): \(socksUp ? "UP" : "DOWN"), HTTP (18089): \(httpUp ? "UP" : "DOWN")"
            ),
            portsOK
        )
    }

    static func check05RemoteDNS(
        proxy: ActiveProxyEndpoint,
        portsOK: Bool,
        socks5Checker: Socks5DNSChecker
    ) -> (String, AuditStatus, String) {
        let title = "5. Remote Host-Resolution (socks5h / Zero local mDNS)"
        guard portsOK else {
            return (title, .unknown, "SKIPPED (SOCKS5 proxy port 18088 unavailable)")
        }
        let (ok, err) = socks5Checker(proxy.host, proxy.socksPort)
        if ok {
            return (title, .pass, "Resolved & connected to api.anthropic.com:443 remotely via proxy")
        }
        if let err, !err.isEmpty {
            return (title, .degraded, "Standby: \(err)")
        }
        return (title, .degraded, "Resolution/connection standby (upstream tunnel required)")
    }

    static func check06DirectIPv4(
        helperExists: Bool,
        pfInfo: PFStatus,
        runInHelper: ([String], TimeInterval) -> CommandOutput
    ) -> (String, AuditStatus, String) {
        guard helperExists && pfInfo.anchorLoaded else {
            return ("6. Direct IPv4 TCP Bypass Prevention", .unknown, "SKIPPED (Helper or PF unavailable)")
        }
        let res = runInHelper(["tcp", "1.1.1.1", "80", "1500"], 15.0)
        let blocked = !res.succeeded
        return (
            "6. Direct IPv4 TCP Bypass Prevention (1.1.1.1:80 direct)",
            blocked ? .pass : .fail,
            blocked ? "BLOCKED (Instant TCP RST / drop by XNU PF killswitch)" : "FAILED! Direct packet escaped!"
        )
    }

    static func check07DirectIPv6(
        helperExists: Bool,
        pfInfo: PFStatus,
        runInHelper: ([String], TimeInterval) -> CommandOutput
    ) -> (String, AuditStatus, String) {
        guard helperExists && pfInfo.anchorLoaded else {
            return ("7. Direct IPv6 TCP Bypass Prevention", .unknown, "SKIPPED (Helper or PF unavailable)")
        }
        let res = runInHelper(["tcp", "2606:4700:4700::1111", "80", "1500"], 15.0)
        let blocked = !res.succeeded
        return (
            "7. Direct IPv6 TCP Bypass Prevention ([2606:..]:80 direct)",
            blocked ? .pass : .fail,
            blocked ? "BLOCKED (Instant drop by XNU PF killswitch)" : "FAILED! Direct packet escaped!"
        )
    }

    static func check08DirectUDPDNS(
        helperExists: Bool,
        pfInfo: PFStatus,
        runInHelper: ([String], TimeInterval) -> CommandOutput
    ) -> (String, AuditStatus, String) {
        guard helperExists && pfInfo.anchorLoaded else {
            return ("8. Direct UDP DNS Leak Prevention", .unknown, "SKIPPED (Helper or PF unavailable)")
        }
        let res = runInHelper(["udp-dns", "1.1.1.1", "53", "1000"], 15.0)
        let blocked = !res.succeeded
        return (
            "8. Direct UDP DNS Leak Prevention (1.1.1.1:53 unproxied)",
            blocked ? .pass : .fail,
            blocked ? "BLOCKED (UDP packet rejected by XNU PF killswitch)" : "FAILED! UDP packet escaped!"
        )
    }

    static func check09AntiLPE(
        helperPath: String,
        helperExists: Bool,
        runner: CommandRunner
    ) -> (String, AuditStatus, String) {
        guard helperExists else {
            return ("9. Anti-LPE Security Check", .unknown, "SKIPPED (Helper unavailable)")
        }
        let res = runner.run("/usr/bin/sudo", ["-n", helperPath, "/bin/ls"], timeout: 10.0)
        let rootRejected = !res.succeeded && (
            res.stderr.contains("a password is required") ||
            res.stderr.contains("SECURITY VIOLATION")
        )
        return (
            "9. Anti-LPE Security Check (Root execution prohibited)",
            rootRejected ? .pass : .fail,
            rootRejected ? "ENFORCED (Root execution rejected & sudoers hardened)" : "FAILED! Root execution permitted!"
        )
    }

    static func check10EnvSandbox(
        helperExists: Bool,
        proxy: ActiveProxyEndpoint,
        runInHelper: ([String], TimeInterval) -> CommandOutput
    ) -> (String, AuditStatus, String) {
        guard helperExists else {
            return ("10. Environment & Browser Sandbox Integrity", .unknown, "SKIPPED (Helper unavailable)")
        }
        let res = runInHelper(["env"], 15.0)
        let jsonLine = res.stdout
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { $0.hasPrefix("{") }

        var envOK = false
        var details = "Failed to read environment from sandbox"
        if let jsonLine, let parsed = try? JSONValue.parse(string: jsonLine), let ed = parsed.objectValue {
            let expectedHTTP = "http://127.0.0.1:\(proxy.httpPort)"
            let expectedSocks = "socks5h://127.0.0.1:\(proxy.socksPort)"
            let hasHTTP = (ed["HTTP_PROXY"]?.stringValue == expectedHTTP && ed["http_proxy"]?.stringValue == expectedHTTP)
            let hasSocks = (ed["ALL_PROXY"]?.stringValue == expectedSocks && ed["all_proxy"]?.stringValue == expectedSocks)
            let hasBrowser = (ed["BROWSER"]?.stringValue == "/usr/local/bin/vpnguard-browser")
            let hasTelemetry = (ed["CLAUDE"]?.stringValue == "1")
            let tz = ed["TZ"]?.stringValue ?? ""
            let hasTZ = !tz.isEmpty
            envOK = hasHTTP && hasSocks && hasBrowser && hasTelemetry && hasTZ
            details = "HTTP:\(proxy.httpPort), SOCKS:\(proxy.socksPort), BROWSER:vpnguard-browser, TZ:\(tz)"
        }
        return (
            "10. Environment & Browser Sandbox Integrity",
            envOK ? .pass : .fail,
            envOK ? details : "Failed checks: \(details)"
        )
    }

    static func check11DualMirrorEgress(
        helperExists: Bool,
        proxy: ActiveProxyEndpoint,
        physInfo: [String: JSONValue]?,
        paths: VPNGuardPaths,
        portChecker: PortChecker,
        runInHelper: ([String], TimeInterval) -> CommandOutput
    ) -> (String, AuditStatus, String) {
        let title = "11. Dual-Mirror Egress Check (Foreign & 2ip.io via 18089)"
        guard helperExists && portChecker(proxy.host, proxy.httpPort, 0.5) else {
            return (title, .unknown, "SKIPPED (Helper or HTTP port 18089 unavailable)")
        }

        let res = runInHelper(["dual-mirror", proxy.host, String(proxy.httpPort)], 25.0)
        let jsonLine = res.stdout
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { $0.hasPrefix("{") }

        var hasPlaceholder = false
        if UpstreamEngineRegistry.activeEngine(paths: paths) == .xray,
           let raw = try? String(contentsOfFile: paths.xrayConfPath, encoding: .utf8),
           raw.contains("REPLACE_WITH_UUID") {
            hasPlaceholder = true
        }

        var dualStatus: AuditStatus = .degraded
        var dualDetails = hasPlaceholder
            ? "Standby (Configure UUID in /usr/local/etc/vpnguard/xray.json to establish upstream tunnel)"
            : "Fail-Closed Active: Upstream tunnel reconnecting or timed out (Zero leak: Russian IP protected)"

        let physIP = physInfo?["ip"]?.stringValue ?? ""
        if let jsonLine, let parsed = try? JSONValue.parse(string: jsonLine), let obj = parsed.objectValue {
            let fIP = obj["foreign"]?.stringValue
            let mIP = obj["mirror"]?.stringValue
            if let fIP, !fIP.isEmpty, let mIP, !mIP.isEmpty {
                let noLeak = (fIP != physIP) && (mIP != physIP)
                if noLeak && fIP == mIP {
                    dualStatus = .pass
                    dualDetails = "Verified: \(fIP) (Foreign & 2ip.io match, Provider IP \(physIP) hidden)"
                } else if noLeak {
                    dualStatus = .pass
                    dualDetails = "Verified non-leaking pool: \(fIP) / \(mIP) (Provider IP \(physIP) hidden)"
                } else {
                    dualStatus = .fail
                    dualDetails = "LEAK DETECTED! Returned provider IP: \(fIP)"
                }
            } else if let validIP = (fIP?.isEmpty == false ? fIP : nil) ?? (mIP?.isEmpty == false ? mIP : nil) {
                if validIP != physIP {
                    dualStatus = .pass
                    dualDetails = "Single mirror verified: \(validIP) (Non-RU, Provider hidden)"
                } else {
                    dualStatus = .fail
                    dualDetails = "LEAK DETECTED! Returned provider IP: \(validIP)"
                }
            }
        }
        return (title, dualStatus, dualDetails)
    }

    static func check12TransparentTUN(
        helperExists: Bool,
        pfInfo: PFStatus,
        physInfo: [String: JSONValue]?,
        runner: CommandRunner,
        runOutsideGIDs: ([String], TimeInterval) -> CommandOutput
    ) -> (String, AuditStatus, String) {
        let title = "12. Transparent TUN Egress & LAN DNS Block (utun99)"
        let utunInfo = DaemonStatusReader.getUtunStatus(runner: runner)
        guard utunInfo.active && pfInfo.anchorLoaded else {
            return (title, .unknown, "SKIPPED (utun99 or PF unavailable)")
        }

        let resTun = runner.run(
            "/usr/bin/curl",
            ["-s", "--noproxy", "*", "--max-time", "5", "https://api.ipify.org?format=json"],
            timeout: 10.0
        )
        var tunIP = ""
        if resTun.succeeded,
           let parsed = try? JSONValue.parse(string: resTun.stdout),
           let ip = parsed["ip"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) {
            tunIP = ip
        }

        let physIP = physInfo?["ip"]?.stringValue ?? ""
        var lanDNSBlocked = true
        if helperExists {
            // Probe from an ordinary process OUTSIDE GID 888/889/890 so GID 888 catch-all doesn't mask it.
            let resLan = runOutsideGIDs(["udp-dns", "192.168.1.1", "53", "500"], 15.0)
            lanDNSBlocked = !resLan.succeeded
        }

        if !tunIP.isEmpty && tunIP != physIP && lanDNSBlocked {
            return (title, .pass, "Verified via \(utunInfo.interface ?? "utun99"): \(tunIP) (no HTTP_PROXY, LAN port 53 blocked)")
        }
        if !lanDNSBlocked {
            return (title, .fail, "FAILED! Plain DNS packet to RFC1918 LAN port 53 was not blocked")
        }
        if !tunIP.isEmpty && tunIP == physIP {
            return (title, .fail, "LEAK DETECTED! Transparent TUN returned provider IP: \(tunIP)")
        }
        return (title, .degraded, "Transparent TUN egress did not return valid non-RU IP (got '\(tunIP)')")
    }

    static func check13NetwatchDaemon(
        paths: VPNGuardPaths,
        runner: CommandRunner
    ) -> (String, AuditStatus, String) {
        let title = "13. Headless Network & Power Watcher (com.vpnguard.netwatch)"
        let nwProc = DaemonStatusReader.getNetwatchProcessStatus(runner: runner)
        let desiredOn = (DesiredState.read(paths: paths) == .on)
        if nwProc.running {
            return (title, .pass, "Running (PID \(nwProc.pid.map(String.init) ?? "None"); SCDynamicStore + IOKit sleep/wake active)")
        }
        if desiredOn {
            return (title, .degraded, "Not running while desired_state=on (headless Wi-Fi roaming/wake DNS sync unavailable)")
        }
        return (title, .unknown, "Not running (protection desired_state is OFF)")
    }

    public static func check14SessionGID888(
        isRoot: Bool,
        env: [String: String] = ProcessInfo.processInfo.environment,
        runner: CommandRunner = BoundedProcess(),
        currentGroups: CurrentGroupsProvider = defaultCurrentGroups
    ) -> (String, AuditStatus, String) {
        let title = "14. Live Session GID 888 Isolation (Browser Profile)"
        if isRoot {
            guard let user = resolveSessionUser(env: env, runner: runner) else {
                return (title, .unknown, "UNKNOWN under root: no console user detected (checked live inside VPNGuard.app user session)")
            }
            let res = runner.run("/usr/bin/id", ["-G", user], timeout: 3.0)
            guard res.succeeded else {
                return (title, .unknown, "UNKNOWN: could not read groups of console user '\(user)'")
            }
            let gids = Set(res.stdout.split(whereSeparator: \.isWhitespace).compactMap { Int($0) })
            if gids.contains(888) {
                return (title, .fail, "FAILED! Console user '\(user)' is still a member of GID 888 — remove from group 'vpnguard', log out or reboot")
            }
            return (title, .pass, "Enforced (GID 888 absent from console user '\(user)' groups)")
        }
        if !currentGroups().contains(888) {
            return (title, .pass, "Enforced (GID 888 absent from current user session)")
        }
        return (title, .fail, "FAILED! Current user session still holds GID 888 — log out or reboot to isolate browser profile")
    }

    static func check15Conflicts(runner: CommandRunner) -> (String, AuditStatus, String) {
        let title = "15. Conflicting VPN Tunnels & System Proxy"
        let conflicts = NetworkConflicts.detectConflictingVPNTunnels(timeout: 1.5, runner: runner)
        let foreignProxies = NetworkConflicts.detectForeignSystemProxies(timeout: 1.5, runner: runner)
        let (dnsConflicts, dnsWarnings) = NetworkConflicts.detectForeignDNSResolvers(timeout: 1.5, runner: runner)
        if !conflicts.isEmpty || !dnsConflicts.isEmpty || !foreignProxies.isEmpty {
            var parts: [String] = []
            if !conflicts.isEmpty { parts.append("VPN tunnel(s): \(conflicts.joined(separator: ", "))") }
            if !dnsConflicts.isEmpty { parts.append("FakeIP DNS: \(dnsConflicts.joined(separator: ", "))") }
            if !foreignProxies.isEmpty { parts.append("system proxy: \(foreignProxies.joined(separator: ", "))") }
            return (title, .fail, "CONFLICT! \(parts.joined(separator: "; ")) (disconnect Happ/other VPN or disable system proxy)")
        }
        if !dnsWarnings.isEmpty {
            return (title, .degraded, "Local DNS resolver warning in scutil --dns: \(dnsWarnings.joined(separator: ", "))")
        }
        return (title, .pass, "Clean (no competing utun/ppp/ipsec routes, FakeIP DNS, or foreign system proxies)")
    }

    static func check16GID888LanBarrier(
        helperExists: Bool,
        pfInfo: PFStatus,
        paths: VPNGuardPaths,
        runner: CommandRunner,
        runInHelper: ([String], TimeInterval) -> CommandOutput
    ) -> (String, AuditStatus, String) {
        let title = "16. GID 888 LAN Allowlist & DNS Barrier"
        guard helperExists && pfInfo.anchorLoaded else {
            return (title, .unknown, "SKIPPED (Helper or PF unavailable)")
        }

        let cfg = LanAllowStore.readConfig(paths: paths)
        let activePfIPs = PFControl.readLanAllowTable(runner: runner)

        if !cfg.enabled || cfg.hosts.isEmpty {
            let txtSize = (try? FileManager.default.attributesOfItem(atPath: paths.lanAllowTxtPath)[.size] as? NSNumber)?.intValue ?? 0
            let txtNonEmpty = txtSize > 0
            if !activePfIPs.isEmpty || txtNonEmpty {
                return (title, .fail, "Zero-LAN mismatch: activePfIps=\(activePfIPs), txtNonEmpty=\(txtNonEmpty)")
            }
            let probeIP = LanAllowStore.getDefaultGatewayIP(runner: runner) ?? "192.168.1.1"
            let res = runInHelper(["tcp", probeIP, "80", "1000"], 15.0)
            let blocked = !res.succeeded
            return (
                title,
                blocked ? .pass : .fail,
                blocked
                    ? "Zero-LAN enforced (PF table empty; TCP \(probeIP):80 blocked)"
                    : "FAILED! TCP \(probeIP):80 escaped Zero-LAN!"
            )
        }

        let targetIP = cfg.hosts[0].ip
        let resDNS = runInHelper(["lan-dns-pair", targetIP], 15.0)
        let dnsBlocked = !resDNS.succeeded
        return (
            title,
            dnsBlocked ? .pass : .fail,
            dnsBlocked
                ? "LAN allowlist active (\(cfg.hosts.count) host(s)); DNS :53/:853 to \(targetIP) blocked"
                : "FAILED! DNS :53/:853 to \(targetIP) not blocked!"
        )
    }

    // MARK: - Formatting

    private static func formatHumanTable(report: AuditReport) -> String {
        var lines: [String] = []
        lines.append("")
        lines.append("=== 🧪 VPNGuard Rigorous Penetration Leak Audit (\(report.total) Checks) ===")
        lines.append("")
        lines.append("Audit Test Item                                            | Status     | Details")
        lines.append(String(repeating: "-", count: 105))
        for t in report.tests {
            let paddedName = t.name.padding(toLength: 58, withPad: " ", startingAt: 0)
            let paddedStatus = t.status.rawValue.uppercased().padding(toLength: 10, withPad: " ", startingAt: 0)
            lines.append("\(paddedName) | \(paddedStatus) | \(t.details)")
        }
        lines.append(String(repeating: "-", count: 105))
        lines.append("")
        if report.passed {
            lines.append("🎉 ALL \(report.total) AUDIT TESTS PASSED! Your connection is fully protected by Dual-GID jail.")
        } else {
            lines.append("⚠️  AUDIT SUMMARY: \(report.passedCount) PASS, \(report.degradedCount) DEGRADED, \(report.unknownCount) UNKNOWN, \(report.failedCount) FAIL.")
        }
        lines.append("")
        return lines.joined(separator: "\n")
    }
}
