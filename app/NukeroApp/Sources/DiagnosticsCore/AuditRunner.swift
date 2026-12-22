import CoreRuntime
import Darwin
import Foundation
import LanCore
import SandboxCore
import StateCore
import SysNetCore
import NukeroSchema

/// Result of `nukero test [--json]`.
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

/// 16-point active leak penetration audit (`nukero test`).
/// Runs sandbox, DNS, IPv6, PF, and daemon checks via native `nukero-cli audit-probe`.
public enum AuditRunner {
    public typealias PortChecker = (_ host: String, _ port: Int, _ timeout: TimeInterval) -> Bool
    public typealias Socks5DNSChecker = (_ host: String, _ socksPort: Int) -> (ok: Bool, error: String?)
    public typealias CurrentGroupsProvider = () -> [Int]
    public typealias ReferenceIPLookup = () -> String?

    /// Result of one direct bypass probe run inside the helper. Only `.noReply` proves "nothing got out".
    public enum ProbeVerdict: Equatable, Sendable {
        case reached
        case noReply
        /// The probe was never sent (bad argument, socket failure, no route): says nothing about PF.
        case notSent(String)
        /// The helper itself did not run or answer (sudo error, timeout, no marker).
        case measurementError(String)
    }

    /// Parse the `NUKERO_PROBE=<outcome>` marker. A bare exit code is never trusted: `sudo` and the
    /// helper also exit 1 when they fail to start.
    static func verdict(_ res: CommandOutput) -> ProbeVerdict {
        if res.timedOut { return .measurementError("helper timed out") }
        for line in res.stdout.components(separatedBy: .newlines) {
            let t = line.trimmingCharacters(in: .whitespaces)
            guard t.hasPrefix("NUKERO_PROBE=") else { continue }
            switch t.dropFirst("NUKERO_PROBE=".count) {
            case "reached": return .reached
            case "noreply": return .noReply
            case "notsent": return .notSent("probe could not be sent")
            case "noroute": return .notSent(noRouteReason)
            default: break
            }
        }
        return .measurementError("no probe result (exit \(res.status))")
    }

    /// Check 7 on a network without an IPv6 route: nothing can leak, but PF blocking was not exercised.
    public static let ipv6UnavailableDetails =
        "No IPv6 in this network: an IPv6 leak is currently impossible, PF blocking was not verified"
    public static let ipv6UnavailableKey = "ipv6-unavailable"

    static let noRouteReason = "no route to destination"

    /// Shared mapping for the "must be blocked" probes.
    private static func bypassItem(
        title: String,
        _ v: ProbeVerdict,
        blocked: String,
        failed: String
    ) -> (String, AuditStatus, String) {
        switch v {
        case .noReply: return (title, .pass, blocked)
        case .reached: return (title, .fail, failed)
        case .notSent(let why): return (title, .unknown, "NOT SENT: \(why); blocking not proven")
        case .measurementError(let why): return (title, .unknown, "MEASUREMENT ERROR: \(why)")
        }
    }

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
        paths: NukeroPaths = .system,
        runner: CommandRunner = BoundedProcess(),
        prober: BypassProbing? = nil,
        isRoot: Bool = (geteuid() == 0),
        env: [String: String] = ProcessInfo.processInfo.environment,
        probeBinaryPath: String? = nil,
        portChecker: @escaping PortChecker = IPProbes.checkPortListening,
        socks5Checker: @escaping Socks5DNSChecker = { host, port in AuditProbe.socks5RemoteDNSProbe(host: host, socksPort: port) },
        currentGroups: @escaping CurrentGroupsProvider = defaultCurrentGroups,
        referenceIP: ReferenceIPLookup? = nil
    ) -> AuditRunOutcome {
        let fm = FileManager.default
        let helperPath = paths.execHelperPath
        let helperExists = fm.fileExists(atPath: helperPath)
        let probeBin = probeBinaryPath ?? (fm.isExecutableFile(atPath: paths.cliBin) ? paths.cliBin : CommandLine.arguments[0])

        let targetUser = isRoot ? resolveSessionUser(env: env, runner: runner) : nil
        let proxy = SandboxProxy.resolveActiveProxy()
        let pfInfo = PFControl.getStatus(paths: paths, runner: runner)
        let defaultGatewayIP = LanAllowStore.getDefaultGatewayIP(runner: runner)
        // The reference (provider) IP is never fetched automatically: only a stored, still-valid
        // value obtained by the explicit `nukero reference acquire` is used; otherwise UNKNOWN.
        let reference = (referenceIP ?? { ReferenceIPStore.currentIP(paths: paths, runner: runner) })()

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

        func runOutsideNukeroGIDs(_ probeArgs: [String], timeout: TimeInterval = 15.0) -> CommandOutput {
            if isRoot {
                return runner.run(
                    "/usr/bin/sudo",
                    ["-u", "nobody", probeBin, "audit-probe"] + probeArgs,
                    timeout: timeout
                )
            }
            return runner.run(probeBin, ["audit-probe"] + probeArgs, timeout: timeout)
        }

        typealias AuditEntry = (name: String, status: AuditStatus, details: String)

        // 1. PF 3-Point Kernel Verification
        let check1 = check01PFKernel(pfInfo: pfInfo)
        let pfOK = (check1.1 == .pass)

        let items: [AuditEntry]
        if runner.allowsConcurrentCommands {
            var slots = [AuditEntry?](repeating: nil, count: 16)
            slots[0] = check1
            let slotsLock = NSLock()
            let group = DispatchGroup()
            let queue = DispatchQueue.global(qos: .userInitiated)
            func runSlot(_ index: Int, _ body: @escaping () -> AuditEntry) {
                group.enter()
                queue.async {
                    let entry = body()
                    slotsLock.lock()
                    slots[index] = entry
                    slotsLock.unlock()
                    group.leave()
                }
            }

            runSlot(1) { check02UpstreamDaemon(pfOK: pfOK, paths: paths, runner: runner) }
            runSlot(2) { check03HappDecoupling(helperExists: helperExists, pfInfo: pfInfo, runInHelper: runInHelper) }
            // Check 4 gates Check 5; run them back-to-back in one slot.
            group.enter()
            queue.async {
                let (check4, portsOK) = check04ProxyPorts(proxy: proxy, pfOK: pfOK, portChecker: portChecker)
                let check5 = check05RemoteDNS(proxy: proxy, portsOK: portsOK, socks5Checker: socks5Checker)
                slotsLock.lock()
                slots[3] = check4
                slots[4] = check5
                slotsLock.unlock()
                group.leave()
            }
            runSlot(5) { check06DirectIPv4(helperExists: helperExists, pfInfo: pfInfo, runInHelper: runInHelper) }
            runSlot(6) { check07DirectIPv6(helperExists: helperExists, pfInfo: pfInfo, runInHelper: runInHelper) }
            runSlot(7) { check08DirectUDPDNS(helperExists: helperExists, pfInfo: pfInfo, runInHelper: runInHelper) }
            runSlot(8) { check09AntiLPE(helperPath: helperPath, helperExists: helperExists, runner: runner) }
            runSlot(9) { check10EnvSandbox(helperExists: helperExists, proxy: proxy, runInHelper: runInHelper) }
            runSlot(10) {
                check11DualMirrorEgress(
                    helperExists: helperExists,
                    proxy: proxy,
                    referenceIP: reference,
                    paths: paths,
                    portChecker: portChecker,
                    runInHelper: runInHelper
                )
            }
            runSlot(11) {
                check12TransparentTUN(
                    helperExists: helperExists,
                    pfInfo: pfInfo,
                    referenceIP: reference,
                    defaultGatewayIP: defaultGatewayIP,
                    runner: runner,
                    runOutsideGIDs: runOutsideNukeroGIDs
                )
            }
            runSlot(12) { check13NetwatchDaemon(paths: paths, runner: runner) }
            runSlot(13) { check14SessionGID888(isRoot: isRoot, env: env, runner: runner, currentGroups: currentGroups) }
            runSlot(14) { check15Conflicts(runner: runner) }
            runSlot(15) {
                check16GID888LanBarrier(
                    helperExists: helperExists,
                    pfInfo: pfInfo,
                    paths: paths,
                    defaultGatewayIP: defaultGatewayIP,
                    runner: runner,
                    runInHelper: runInHelper
                )
            }

            group.wait()
            items = slots.compactMap { $0 }
        } else {
            var seq: [AuditEntry] = [check1]
            seq.append(check02UpstreamDaemon(pfOK: pfOK, paths: paths, runner: runner))
            seq.append(check03HappDecoupling(helperExists: helperExists, pfInfo: pfInfo, runInHelper: runInHelper))
            let (check4, portsOK) = check04ProxyPorts(proxy: proxy, pfOK: pfOK, portChecker: portChecker)
            seq.append(check4)
            seq.append(check05RemoteDNS(proxy: proxy, portsOK: portsOK, socks5Checker: socks5Checker))
            seq.append(check06DirectIPv4(helperExists: helperExists, pfInfo: pfInfo, runInHelper: runInHelper))
            seq.append(check07DirectIPv6(helperExists: helperExists, pfInfo: pfInfo, runInHelper: runInHelper))
            seq.append(check08DirectUDPDNS(helperExists: helperExists, pfInfo: pfInfo, runInHelper: runInHelper))
            seq.append(check09AntiLPE(helperPath: helperPath, helperExists: helperExists, runner: runner))
            seq.append(check10EnvSandbox(helperExists: helperExists, proxy: proxy, runInHelper: runInHelper))
            seq.append(check11DualMirrorEgress(
                helperExists: helperExists,
                proxy: proxy,
                referenceIP: reference,
                paths: paths,
                portChecker: portChecker,
                runInHelper: runInHelper
            ))
            seq.append(check12TransparentTUN(
                helperExists: helperExists,
                pfInfo: pfInfo,
                referenceIP: reference,
                defaultGatewayIP: defaultGatewayIP,
                runner: runner,
                runOutsideGIDs: runOutsideNukeroGIDs
            ))
            seq.append(check13NetwatchDaemon(paths: paths, runner: runner))
            seq.append(check14SessionGID888(isRoot: isRoot, env: env, runner: runner, currentGroups: currentGroups))
            seq.append(check15Conflicts(runner: runner))
            seq.append(check16GID888LanBarrier(
                helperExists: helperExists,
                pfInfo: pfInfo,
                paths: paths,
                defaultGatewayIP: defaultGatewayIP,
                runner: runner,
                runInHelper: runInHelper
            ))
            items = seq
        }

        let tests = items.enumerated().map { idx, item in
            AuditTestItem(
                id: idx + 1,
                name: item.name,
                passed: item.status == .pass,
                status: item.status,
                details: item.details,
                detailsKey: item.details == ipv6UnavailableDetails ? ipv6UnavailableKey : nil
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
        paths: NukeroPaths,
        runner: CommandRunner
    ) -> (String, AuditStatus, String) {
        let engine = UpstreamEngineRegistry.activeEngine(paths: paths)
        let title = UpstreamEngineRegistry.spec(for: engine, paths: paths).title
        let proc = (engine == .xray)
            ? DaemonStatusReader.getXrayProcessStatus(runner: runner)
            : UpstreamEngineRegistry.getEngineProcessStatus(engine, paths: paths, runner: runner)
        let groupOK = (proc.group == "nukero-proxy" || proc.group == "889")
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
        return bypassItem(
            title: "3. Happ Decoupling Prevention (lo0:10808/10809 blocked)",
            verdict(res),
            blocked: "BLOCKED (PF explicitly rejects loopback connections to Happ)",
            failed: "FAILED! Happ loopback port accessible!"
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
        return bypassItem(
            title: "6. Direct IPv4 TCP Bypass Prevention (1.1.1.1:80 direct)",
            verdict(res),
            blocked: "BLOCKED (Instant TCP RST / drop by XNU PF killswitch)",
            failed: "FAILED! Direct packet escaped!"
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
        if case .notSent(let why) = verdict(res), why == noRouteReason {
            return ("7. Direct IPv6 TCP Bypass Prevention ([2606:..]:80 direct)", .unknown, ipv6UnavailableDetails)
        }
        return bypassItem(
            title: "7. Direct IPv6 TCP Bypass Prevention ([2606:..]:80 direct)",
            verdict(res),
            blocked: "BLOCKED (Instant drop by XNU PF killswitch)",
            failed: "FAILED! Direct packet escaped!"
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
        return bypassItem(
            title: "8. Direct UDP DNS Leak Prevention (1.1.1.1:53 unproxied)",
            verdict(res),
            blocked: "BLOCKED (UDP packet rejected by XNU PF killswitch)",
            failed: "FAILED! UDP packet escaped!"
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
            let hasBrowser = (ed["BROWSER"]?.stringValue == "/usr/local/bin/nukero-browser")
            let hasTelemetry = (ed["CLAUDE"]?.stringValue == "1")
            let tz = ed["TZ"]?.stringValue ?? ""
            let hasTZ = !tz.isEmpty
            envOK = hasHTTP && hasSocks && hasBrowser && hasTelemetry && hasTZ
            details = "HTTP:\(proxy.httpPort), SOCKS:\(proxy.socksPort), BROWSER:nukero-browser, TZ:\(tz)"
        }
        return (
            "10. Environment & Browser Sandbox Integrity",
            envOK ? .pass : .fail,
            envOK ? details : "Failed checks: \(details)"
        )
    }

    /// Accept only a syntactically valid IPv4/IPv6 literal (mirror replies may be HTML error pages).
    static func validIPLiteral(_ raw: String?) -> String? {
        guard let t = raw?.trimmingCharacters(in: .whitespacesAndNewlines), !t.isEmpty, t.count <= 45 else { return nil }
        var a4 = in_addr(), a6 = in6_addr()
        if inet_pton(AF_INET, t, &a4) == 1 || inet_pton(AF_INET6, t, &a6) == 1 { return t }
        return nil
    }

    static func check11DualMirrorEgress(
        helperExists: Bool,
        proxy: ActiveProxyEndpoint,
        referenceIP: String?,
        paths: NukeroPaths,
        portChecker: PortChecker,
        runInHelper: ([String], TimeInterval) -> CommandOutput
    ) -> (String, AuditStatus, String) {
        let title = "11. Dual-Mirror Egress Check (Foreign & 2ip.io via 18089)"
        guard helperExists && portChecker(proxy.host, proxy.httpPort, 0.5) else {
            return (title, .unknown, "SKIPPED (Helper or HTTP port 18089 unavailable)")
        }

        let res = runInHelper(["dual-mirror", proxy.host, String(proxy.httpPort)], 25.0)
        if res.timedOut {
            return (title, .unknown, "MEASUREMENT ERROR: helper timed out (tunnel may be reconnecting)")
        }
        let jsonLine = res.stdout
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first { $0.hasPrefix("{") }
        guard res.succeeded, let jsonLine,
              let obj = (try? JSONValue.parse(string: jsonLine))?.objectValue else {
            return (title, .unknown, "MEASUREMENT ERROR: helper did not return a result (exit \(res.status))")
        }

        var placeholder = false
        if UpstreamEngineRegistry.activeEngine(paths: paths) == .xray,
           let raw = try? String(contentsOfFile: paths.xrayConfPath, encoding: .utf8),
           raw.contains("REPLACE_WITH_UUID") {
            placeholder = true
        }

        let seen = [validIPLiteral(obj["foreign"]?.stringValue), validIPLiteral(obj["mirror"]?.stringValue)].compactMap { $0 }
        guard !seen.isEmpty else {
            return (title, .unknown, placeholder
                ? "Standby (Configure UUID in /usr/local/etc/nukero/xray.json to establish upstream tunnel)"
                : "No valid answer from the mirrors (timeout, error page or tunnel reconnecting); nothing can be concluded")
        }
        guard let referenceIP else {
            return (title, .unknown, "Exit address observed, but the provider (reference) IP is unknown, so a leak cannot be ruled out. Use \"Get reference IP\".")
        }
        if seen.contains(referenceIP) {
            return (title, .fail, "LEAK DETECTED! A mirror returned the reference (provider) IP")
        }
        let distinct = Set(seen)
        if seen.count == 2 && distinct.count == 2 {
            return (title, .pass, "Verified exit pool: the two mirrors report different addresses, none is the reference IP")
        }
        if seen.count == 1 {
            return (title, .pass, "Single mirror answered; its address is not the reference IP")
        }
        return (title, .pass, "Both mirrors agree; the address is not the reference IP")
    }

    static func isRFC1918(_ ip: String) -> Bool {
        let p = ip.split(separator: ".").compactMap { Int($0) }
        guard p.count == 4 else { return false }
        return p[0] == 10 || (p[0] == 172 && (16...31).contains(p[1])) || (p[0] == 192 && p[1] == 168)
    }

    static func check12TransparentTUN(
        helperExists: Bool,
        pfInfo: PFStatus,
        referenceIP: String?,
        defaultGatewayIP: String? = nil,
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
        var tunIP: String?
        if resTun.succeeded,
           let parsed = try? JSONValue.parse(string: resTun.stdout) {
            tunIP = validIPLiteral(parsed["ip"]?.stringValue)
        }

        // LAN DNS probe goes to the gateway of the physical interface, never to an invented address.
        var lan: ProbeVerdict?
        var lanNote = ""
        if !helperExists {
            lanNote = "helper unavailable"
        } else if let gw = defaultGatewayIP ?? LanAllowStore.getDefaultGatewayIP(runner: runner), isRFC1918(gw) {
            // Probe from an ordinary process OUTSIDE GID 888/889/890 so GID 888 catch-all doesn't mask it.
            lan = verdict(runOutsideGIDs(["udp-dns", gw, "53", "500"], 15.0))
        } else {
            lanNote = "no private gateway on the physical interface"
        }

        // LAN DNS barrier is judged on its own and always reported, with or without a reference IP.
        let lanText: String
        switch lan {
        case .reached?: lanText = "LAN DNS barrier: FAILED (plain DNS packet to the gateway port 53 was not blocked)"
        case .noReply?: lanText = "LAN DNS barrier: BLOCKED (gateway port 53)"
        case .notSent(let why)?: lanText = "LAN DNS barrier: not verified (probe not sent: \(why))"
        case .measurementError(let why)?: lanText = "LAN DNS barrier: not verified (\(why))"
        case nil: lanText = "LAN DNS barrier: not verified (\(lanNote))"
        }
        let lanFailed: Bool = { if case .reached? = lan { return true }; return false }()
        let lanBlocked: Bool = { if case .noReply? = lan { return true }; return false }()

        let egressText: String
        var egressFailed = false
        var egressVerified = false
        if let tunIP, let referenceIP {
            if tunIP == referenceIP {
                egressFailed = true
                egressText = "egress: LEAK, TUN returned the reference (provider) IP"
            } else {
                egressVerified = true
                egressText = "egress via \(utunInfo.interface ?? "utun99") differs from the reference IP"
            }
        } else if tunIP == nil {
            egressText = "egress: address not obtained (timeout or invalid reply)"
        } else {
            egressText = "egress: not compared, reference (provider) IP unknown"
        }
        let details = "\(lanText); \(egressText)"
        if lanFailed || egressFailed { return (title, .fail, details) }
        if lanBlocked && egressVerified { return (title, .pass, details) }
        return (title, .unknown, details)
    }

    static func check13NetwatchDaemon(
        paths: NukeroPaths,
        runner: CommandRunner
    ) -> (String, AuditStatus, String) {
        let title = "13. Headless Network & Power Watcher (com.nukero.netwatch)"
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
                return (title, .unknown, "UNKNOWN under root: no console user detected (checked live inside Nukero.app user session)")
            }
            let res = runner.run("/usr/bin/id", ["-G", user], timeout: 3.0)
            guard res.succeeded else {
                return (title, .unknown, "UNKNOWN: could not read groups of console user '\(user)'")
            }
            let gids = Set(res.stdout.split(whereSeparator: \.isWhitespace).compactMap { Int($0) })
            if gids.contains(888) {
                return (title, .fail, "FAILED! Console user '\(user)' is still a member of GID 888 — remove from group 'nukero', log out or reboot")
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
        paths: NukeroPaths,
        defaultGatewayIP: String? = nil,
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
            guard let probeIP = defaultGatewayIP ?? LanAllowStore.getDefaultGatewayIP(runner: runner), isRFC1918(probeIP) else {
                return (title, .unknown, "No private gateway on the physical interface; Zero-LAN probe not sent")
            }
            let res = runInHelper(["tcp", probeIP, "80", "1000"], 15.0)
            return bypassItem(
                title: title,
                verdict(res),
                blocked: "Zero-LAN enforced (PF table empty; TCP gateway:80 blocked)",
                failed: "FAILED! TCP gateway:80 escaped Zero-LAN!"
            )
        }

        let targetIP = cfg.hosts[0].ip
        let resDNS = runInHelper(["lan-dns-pair", targetIP], 15.0)
        return bypassItem(
            title: title,
            verdict(resDNS),
            blocked: "LAN allowlist active (\(cfg.hosts.count) host(s)); DNS :53/:853 to the allowed host blocked",
            failed: "FAILED! DNS :53/:853 to the allowed LAN host not blocked!"
        )
    }

    // MARK: - Formatting

    private static func formatHumanTable(report: AuditReport) -> String {
        var lines: [String] = []
        lines.append("")
        lines.append("=== 🧪 Nukero Rigorous Penetration Leak Audit (\(report.total) Checks) ===")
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
