import BypassProbeCore
import CoreRuntime
import Darwin
import Foundation
import RoutingCore
import ServerCore
import StateCore
import SysNetCore
import NukeroSchema

/// Output of a lifecycle CLI command (`on`, `off`, `dns-sync`, `resume-if-expired`).
public struct LifecycleOutput: Equatable, Sendable {
    public let exitCode: Int32
    public let stdout: String
    public let stderr: String

    public init(exitCode: Int32, stdout: String = "", stderr: String = "") {
        self.exitCode = exitCode
        self.stdout = stdout
        self.stderr = stderr
    }
}

/// Protection lifecycle controller (`nukero on`, `off`, `dns-sync`, `resume-if-expired`).
///
/// All mutating paths run under `StateLock` (order: state lock -> PF lock in `nukero-pf-boot.sh`).
public enum LifecycleController {
    public typealias PortChecker = (_ host: String, _ port: Int, _ timeout: TimeInterval) -> Bool
    public typealias NowProvider = () -> TimeInterval
    public typealias SleepFn = (_ seconds: TimeInterval) -> Void

    public static let defaultSleep: SleepFn = { seconds in
        if seconds > 0 {
            Thread.sleep(forTimeInterval: seconds)
        }
    }

    public static let defaultNow: NowProvider = {
        Date().timeIntervalSince1970
    }

    // MARK: - Helpers

    private static func encodeJSON(_ value: JSONValue) -> String {
        guard let data = try? value.encodeData(pretty: false, sortedKeys: false) else {
            return #"{"status":"error","message":"internal json encoding error"}"#
        }
        return String(decoding: data, as: UTF8.self)
    }

    private static func jsonError(_ message: String) -> String {
        encodeJSON(.object([
            "status": .string("error"),
            "message": .string(SecretRedactor.redact(message)),
        ]))
    }

    private static func allEngineServices(paths: NukeroPaths) -> [String] {
        UpstreamEngineKind.allCases.map { UpstreamEngineRegistry.engineService($0, paths: paths) }
    }

    // MARK: - Core Disable (shared by `off`)

    /// Disarm PF kill-switch, stop sing-box and both upstream engines, and restore original system DNS.
    /// Every step runs even when an earlier one fails; the end state is verified against the kernel
    /// and the process table. Returns the problems found (empty when protection is fully off).
    public static func disableProtectionCore(
        quiet: Bool = false,
        paths: NukeroPaths = .system,
        runner: CommandRunner = BoundedProcess(),
        sleepFn: SleepFn = defaultSleep
    ) -> (problems: [String], stdout: [String], stderr: [String]) {
        var problems: [String] = []
        var outLines: [String] = []
        var errLines: [String] = []

        if !quiet {
            outLines.append("")
            outLines.append("=== ⚠️  Disabling Nukero Protection (Captive Portal Mode) ===")
            outLines.append("")
            outLines.append("[1/3] Disarming PF Kill-Switch...")
        }

        let resPF = runner.run(paths.pfBootScriptPath, ["off"], timeout: 15.0)
        if !resPF.succeeded {
            let detail: String
            if resPF.timedOut {
                detail = "timed out after 15s"
            } else {
                let errTrim = resPF.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                let outTrim = resPF.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                detail = !errTrim.isEmpty ? errTrim : (!outTrim.isEmpty ? outTrim : "exit \(resPF.status)")
            }
            problems.append("PF disarm failed: \(detail)")
        }
        if !quiet && problems.isEmpty {
            outLines.append("    ✓ PF Kill-Switch disarm requested")
        }

        if !quiet {
            outLines.append("")
            outLines.append("[2/3] Stopping nukero-singbox & upstream engine daemons...")
        }
        let services = ["system/com.nukero.singbox"] + allEngineServices(paths: paths)
        let procNames = ["nukero-singbox"] + UpstreamEngineKind.allCases.map {
            UpstreamEngineRegistry.spec(for: $0, paths: paths).processName
        }

        if runner.allowsConcurrentCommands {
            let group = DispatchGroup()
            let queue = DispatchQueue.global(qos: .userInitiated)
            let errLock = NSLock()
            for svc in services {
                group.enter()
                queue.async {
                    let res = runner.run(Launchctl.binary, ["bootout", svc], timeout: 15.0)
                    if res.timedOut && !quiet {
                        errLock.lock()
                        errLines.append("    [!] launchctl bootout \(svc) warning: timed out after 15s")
                        errLock.unlock()
                    }
                    group.leave()
                }
            }
            group.wait()
            sleepFn(0.5)
            for procName in procNames {
                group.enter()
                queue.async {
                    let res = runner.run("/usr/bin/pkill", ["-9", "-x", procName], timeout: 5.0)
                    if res.timedOut && !quiet {
                        errLock.lock()
                        errLines.append("    [!] pkill \(procName) warning: timed out after 5s")
                        errLock.unlock()
                    }
                    group.leave()
                }
            }
            group.wait()
        } else {
            for svc in services {
                let res = runner.run(Launchctl.binary, ["bootout", svc], timeout: 15.0)
                if res.timedOut && !quiet {
                    errLines.append("    [!] launchctl bootout \(svc) warning: timed out after 15s")
                }
            }
            sleepFn(0.5)
            for procName in procNames {
                let res = runner.run("/usr/bin/pkill", ["-9", "-x", procName], timeout: 5.0)
                if res.timedOut && !quiet {
                    errLines.append("    [!] pkill \(procName) warning: timed out after 5s")
                }
            }
        }

        // End state, read back from the kernel and the process table rather than trusted from exit codes.
        let anchorStillLoaded: Bool?
        let procChecks: [(String, EngineProcessSnapshot)]
        if runner.allowsConcurrentCommands {
            let group = DispatchGroup()
            let queue = DispatchQueue.global(qos: .userInitiated)
            var _anchorLoaded: Bool?
            var _sb = EngineProcessSnapshot()
            var _xray = EngineProcessSnapshot()
            var _awg = EngineProcessSnapshot()
            group.enter(); queue.async { _anchorLoaded = PFControl.anchorPresence(runner: runner); group.leave() }
            group.enter(); queue.async { _sb = DaemonStatusReader.getSingboxProcessStatus(runner: runner); group.leave() }
            group.enter(); queue.async { _xray = DaemonStatusReader.getXrayProcessStatus(runner: runner); group.leave() }
            group.enter(); queue.async { _awg = UpstreamEngineRegistry.getEngineProcessStatus(.amneziaWG, paths: paths, runner: runner); group.leave() }
            group.wait()
            anchorStillLoaded = _anchorLoaded
            procChecks = [("nukero-singbox", _sb), ("nukero-xray", _xray), ("nukero-awg", _awg)]
        } else {
            anchorStillLoaded = PFControl.anchorPresence(runner: runner)
            procChecks = [
                ("nukero-singbox", DaemonStatusReader.getSingboxProcessStatus(runner: runner)),
                ("nukero-xray", DaemonStatusReader.getXrayProcessStatus(runner: runner)),
                ("nukero-awg", UpstreamEngineRegistry.getEngineProcessStatus(.amneziaWG, paths: paths, runner: runner)),
            ]
        }
        if anchorStillLoaded == nil {
            problems.append("Could not verify PF anchor removal")
        } else if anchorStillLoaded == true {
            problems.append("PF kill-switch is still armed (anchor nukero has rules)")
        }
        for (name, status) in procChecks {
            if status.running {
                let pidStr = status.pid.map(String.init) ?? "None"
                problems.append("\(name) is still running (PID \(pidStr))")
            } else if !quiet {
                outLines.append("    ✓ \(name) stopped")
            }
        }

        if !quiet {
            outLines.append("")
            outLines.append("[3/3] Restoring original DNS and flushing caches...")
        }
        let dns = SystemDNS(
            runner: runner,
            managedServer: NukeroConstants.managedDNSServer,
            backupPath: paths.dnsBackupPath
        )
        let dnsOutcome = dns.restore()
        if !dnsOutcome.ok { problems.append(dnsOutcome.message) }
        if !quiet {
            if dnsOutcome.ok {
                outLines.append("    ✓ \(dnsOutcome.message)")
            } else {
                outLines.append("    [!] \(dnsOutcome.message)")
            }
        }

        return (problems, outLines, errLines)
    }

    // MARK: - `nukero on [--force]`

    public static func turnOn(
        force: Bool = false,
        paths: NukeroPaths = .system,
        runner: CommandRunner = BoundedProcess(),
        prober: BypassProbing? = nil,
        isRoot: Bool = (geteuid() == 0),
        portChecker: PortChecker = IPProbes.checkPortListening,
        sleepFn: SleepFn = defaultSleep
    ) -> LifecycleOutput {
        guard isRoot else {
            return LifecycleOutput(
                exitCode: 1,
                stderr: "[!] 'nukero on' requires root privileges. Run: sudo nukero on"
            )
        }

        do {
            return try StateLock.withLock(timeout: 15.0, paths: paths) {
                turnOnLocked(
                    force: force,
                    paths: paths,
                    runner: runner,
                    prober: prober,
                    portChecker: portChecker,
                    sleepFn: sleepFn
                )
            }
        } catch {
            return LifecycleOutput(
                exitCode: 1,
                stderr: "[!] \(SecretRedactor.redact("\(error)"))"
            )
        }
    }

    /// Caller MUST hold `StateLock` before calling `turnOnLocked`.
    public static func turnOnLocked(
        force: Bool = false,
        paths: NukeroPaths = .system,
        runner: CommandRunner = BoundedProcess(),
        prober: BypassProbing? = nil,
        portChecker: PortChecker = IPProbes.checkPortListening,
        sleepFn: SleepFn = defaultSleep
    ) -> LifecycleOutput {
        var outLines: [String] = []
        var errLines: [String] = []

        func result(_ code: Int32) -> LifecycleOutput {
            LifecycleOutput(
                exitCode: code,
                stdout: outLines.joined(separator: "\n"),
                stderr: errLines.joined(separator: "\n")
            )
        }

        let resolvedProber = prober ?? BypassProbeClient(paths: paths, runner: runner)

        guard let serverStore = try? ServerStore.load(paths: paths) else {
            errLines.append(ServerStore.readFailure)
            return result(1)
        }
        if FileManager.default.fileExists(atPath: paths.serversFilePath),
           RelayEndpointResolver.findServerById(store: serverStore, serverId: serverStore["activeId"]?.stringValue) == nil {
            errLines.append("[!] Select a server before enabling protection")
            return result(1)
        }
        // Guard against active third-party VPN tunnels, FakeIP DNS, or foreign system proxies.
        let dnsConflicts: [String]
        let dnsWarnings: [String]
        let conflicts: [String]
        let foreignProxies: [String]
        if runner.allowsConcurrentCommands && !force {
            let group = DispatchGroup()
            let queue = DispatchQueue.global(qos: .userInitiated)
            var _dns: (conflicts: [String], warnings: [String]) = ([], [])
            var _conflicts: [String] = []
            var _proxies: [String] = []
            group.enter(); queue.async { _dns = NetworkConflicts.detectForeignDNSResolvers(timeout: 1.5, runner: runner); group.leave() }
            group.enter(); queue.async { _conflicts = NetworkConflicts.detectConflictingVPNTunnels(timeout: 1.5, runner: runner); group.leave() }
            group.enter(); queue.async { _proxies = NetworkConflicts.detectForeignSystemProxies(timeout: 1.5, runner: runner); group.leave() }
            group.wait()
            dnsConflicts = _dns.conflicts
            dnsWarnings = _dns.warnings
            conflicts = _conflicts
            foreignProxies = _proxies
        } else {
            (dnsConflicts, dnsWarnings) = NetworkConflicts.detectForeignDNSResolvers(timeout: 1.5, runner: runner)
            conflicts = force ? [] : NetworkConflicts.detectConflictingVPNTunnels(timeout: 1.5, runner: runner)
            foreignProxies = force ? [] : NetworkConflicts.detectForeignSystemProxies(timeout: 1.5, runner: runner)
        }
        if !force {
            var reasons: [String] = []
            if !conflicts.isEmpty {
                reasons.append("VPN tunnel(s): \(conflicts.joined(separator: ", "))")
            }
            if !dnsConflicts.isEmpty {
                reasons.append("FakeIP DNS: \(dnsConflicts.joined(separator: ", "))")
            }
            if !foreignProxies.isEmpty {
                reasons.append("system proxy: \(foreignProxies.joined(separator: ", "))")
            }
            if !reasons.isEmpty {
                errLines.append(
                    "[!] Conflict detected (\(reasons.joined(separator: "; "))). " +
                    "Disconnect Happ / other VPN or disable its system proxy before enabling Nukero (or pass --force)."
                )
                return result(1)
            }
        }

        if !dnsWarnings.isEmpty {
            errLines.append(
                "[!] Warning: Local DNS resolver active in scutil --dns (\(dnsWarnings.joined(separator: ", ")))."
            )
        }

        // Cancel any pending Wi-Fi pause timer & watcher when enabling protection manually.
        PauseStateStore.clearPauseState(paths: paths, killWatcher: true, runner: runner)

        outLines.append("")
        outLines.append("=== 🛡️  Enabling Nukero Unified System Protection ===")
        outLines.append("")

        // 1. Resolve active relay and prepare pf.egress.conf + sing-box.json BEFORE arming PF.
        outLines.append("[1/5] Preparing relay egress & sing-box configuration...")
        var preparedByActivator = false
        if ServerStore.needsReconnect(serverStore, paths: paths),
           let id = serverStore["activeId"]?.stringValue, !id.isEmpty {
            let prepared = ServerActivator.activate(serverId: id, paths: paths, runner: runner,
                                                    prober: resolvedProber, preparingStartup: true)
            guard prepared.ok else {
                errLines.append("[!] Pending server configuration could not be prepared")
                return result(1)
            }
            preparedByActivator = true
        }
        if !preparedByActivator {
            let (currentRules, _) = SingBoxBuilder.readRules(paths: paths, createIfMissing: false)

            var (relayIPs, relayPort) = RelayEndpointResolver.getActiveRelayEndpoint(paths: paths, prober: resolvedProber)
            if relayIPs.isEmpty {
                var activeHost = ""
                let fm = FileManager.default
                if let activeSrv = RelayEndpointResolver.findServerById(store: serverStore, serverId: serverStore["activeId"]?.stringValue) {
                    let egress = RelayEndpointResolver.effectiveEgressServer(store: serverStore, server: activeSrv)
                    activeHost = (egress["host"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                    relayPort = egress["port"]?.intValue ?? 443
                }
                if activeHost.isEmpty,
                   fm.fileExists(atPath: paths.xrayConfPath),
                   let data = try? Data(contentsOf: URL(fileURLWithPath: paths.xrayConfPath)),
                   let parsed = try? JSONValue.parse(data: data),
                   let xrayRoot = parsed.objectValue {
                    let extracted = RelayEndpointResolver.extractXrayEndpoint(xrayRoot)
                    activeHost = extracted.address
                    relayPort = extracted.port
                }
                if !activeHost.isEmpty {
                    relayIPs = resolvedProber.resolveIPv4DirectViaGID890(hostname: activeHost)
                }
            }

            if !relayIPs.isEmpty {
                let portRange = RelayEndpointResolver.getActiveRelayPortRange(paths: paths)
                let egressRes = PFEgress.apply(
                    ips: relayIPs,
                    port: String(relayPort),
                    udpPortRange: portRange,
                    file: paths.pfEgressFile,
                    load: false,
                    runner: runner
                )
                if !egressRes.ok {
                    errLines.append("    [!] Error updating pf.egress.conf: \(egressRes.message)")
                    return result(1)
                }
            }

            let tmpSB = "\(paths.singboxConfPath).tmp_\(getpid())"
            defer {
                if FileManager.default.fileExists(atPath: tmpSB) {
                    try? FileManager.default.removeItem(atPath: tmpSB)
                }
            }
            do {
                let sbCfg = try SingBoxBuilder.buildConfig(rules: currentRules, relayIPs: relayIPs, paths: paths)
                let sbData = try sbCfg.encodeData(pretty: true, sortedKeys: false)
                try AtomicFile.write(sbData, to: tmpSB, mode: 0o600)

                let sbBin = FileManager.default.fileExists(atPath: paths.singboxBin) ? paths.singboxBin : "sing-box"
                let resSB = runner.run(sbBin, ["check", "-c", tmpSB], timeout: 10.0)
                if resSB.succeeded {
                    guard rename(tmpSB, paths.singboxConfPath) == 0 else {
                        errLines.append("    [!] Error rebuilding sing-box.json: rename failed (errno \(errno))")
                        return result(1)
                    }
                    _ = chmod(paths.singboxConfPath, 0o600)
                } else {
                    let errTrim = resSB.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    let outTrim = resSB.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                    let detail = !errTrim.isEmpty ? errTrim : (!outTrim.isEmpty ? outTrim : "exit \(resSB.status)")
                    errLines.append("    [!] sing-box config check failed: \(detail)")
                    return result(1)
                }
            } catch {
                errLines.append("    [!] Error rebuilding sing-box.json: \(SecretRedactor.redact("\(error)"))")
                return result(1)
            }

            RelayEndpointResolver.syncActiveServerMetadata(paths: paths)

            let engineForAWG = UpstreamEngineRegistry.activeEngine(paths: paths)
            if engineForAWG == .amneziaWG {
                let awgServer = RelayEndpointResolver.findServerById(store: serverStore, serverId: serverStore["activeId"]?.stringValue) ?? [:]
                let (_, awgErr) = ServerActivator.syncAWGDaemonConfig(
                    server: awgServer,
                    relayIPs: relayIPs,
                    paths: paths,
                    runner: runner
                )
                if !awgErr.isEmpty {
                    errLines.append("    [!] AmneziaWG config error: \(awgErr)")
                    return result(1)
                }
            }
        }

        let engine = UpstreamEngineRegistry.activeEngine(paths: paths)

        // Persist desired_state='on' strictly AFTER config validation and BEFORE calling nukero-pf-boot.sh on.
        do {
            try DesiredState.write(.on, paths: paths)
        } catch {
            errLines.append("    [!] Failed persisting desired_state: \(error)")
            return result(1)
        }

        // 2. Arm PF anchor rules BEFORE starting daemons (Fail-Closed).
        outLines.append("")
        outLines.append("[2/5] Arming System Fail-Closed PF Kill-Switch...")
        LogRotation.rotateDaemonLogIfNeeded(path: paths.logPfPath)
        Launchctl.setServiceEnabled("system/com.nukero.pf", enabled: true, runner: runner)
        let resPF = runner.run(paths.pfBootScriptPath, ["on", "--no-dns-sync"], timeout: 15.0)
        if resPF.succeeded {
            // Flush stale direct PF states on physical interfaces BEFORE starting xray/awg/sing-box.
            PFControl.killNonTunnelPFStates(runner: runner)
            outLines.append("    ✓ PF Kill-Switch armed successfully (Fail-Closed active)")
        } else {
            let detail: String
            if resPF.timedOut {
                detail = "nukero-pf-boot.sh timed out after 15s"
            } else {
                let errTrim = resPF.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                let outTrim = resPF.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                detail = !errTrim.isEmpty ? errTrim : (!outTrim.isEmpty ? outTrim : "nukero-pf-boot.sh failed")
            }
            errLines.append("    [!] Error arming PF: \(detail)")
            return result(1)
        }

        // 3. Start the active upstream engine LaunchDaemon (GID 889); the other engine stays disabled.
        let spec = UpstreamEngineRegistry.spec(for: engine, paths: paths)
        outLines.append("")
        outLines.append("[3/5] Starting \(spec.processName) LaunchDaemon (GID 889)...")
        let start = UpstreamEngineRegistry.startEngine(engine, paths: paths, runner: runner)
        guard start.ok else {
            errLines.append("    [!] \(start.error) (PF Kill-Switch remains armed)")
            return result(1)
        }

        var engineReady = false
        for _ in 0..<10 {
            if portChecker(NukeroConstants.loopbackHost, NukeroConstants.socksPort, 0.5) {
                engineReady = true
                break
            }
            sleepFn(0.3)
        }

        let engineProc = (engine == .xray)
            ? DaemonStatusReader.getXrayProcessStatus(runner: runner)
            : UpstreamEngineRegistry.getEngineProcessStatus(engine, paths: paths, runner: runner)
        if engineProc.running && engineReady {
            let pidStr = engineProc.pid.map(String.init) ?? "None"
            let grpStr = engineProc.group ?? "889"
            outLines.append("    ✓ \(spec.processName) is running (PID \(pidStr), GID \(grpStr))")
        } else {
            errLines.append("    [!] \(spec.processName) failed to become ready (PF Kill-Switch remains armed)")
        }

        // 4. Start sing-box LaunchDaemon (GID 890).
        outLines.append("")
        outLines.append("[4/5] Starting nukero-singbox LaunchDaemon (GID 890)...")
        LogRotation.rotateDaemonLogIfNeeded(path: paths.logSingboxPath)
        Launchctl.setServiceEnabled("system/com.nukero.singbox", enabled: true, runner: runner)
        let (sbLcOk, sbLcErr) = Launchctl.startOrRestart(
            service: "system/com.nukero.singbox",
            plistPath: "/Library/LaunchDaemons/com.nukero.singbox.plist",
            runner: runner
        )
        if !sbLcOk && !sbLcErr.isEmpty {
            errLines.append("    [!] \(sbLcErr)")
        }

        var utunReady = false
        for _ in 0..<15 {
            if DaemonStatusReader.getUtunStatus(runner: runner).active {
                utunReady = true
                break
            }
            sleepFn(0.3)
        }

        let singboxProc = DaemonStatusReader.getSingboxProcessStatus(runner: runner)
        if singboxProc.running && utunReady {
            let pidStr = singboxProc.pid.map(String.init) ?? "None"
            outLines.append("    ✓ nukero-singbox is running (PID \(pidStr), interface utun99, IP 172.19.0.1)")
        } else {
            errLines.append("    [!] nukero-singbox failed to bring up utun99 (PF Kill-Switch remains armed)")
        }

        // 5. Lock hardware DNS to 1.1.1.1 (routed into utun99 hijack-dns) & flush mDNSResponder.
        outLines.append("")
        outLines.append("[5/5] Syncing system DNS & flushing mDNSResponder cache...")
        let dns = SystemDNS(
            runner: runner,
            managedServer: NukeroConstants.managedDNSServer,
            backupPath: paths.dnsBackupPath
        )
        let dnsOutcome = dns.sync()
        if dnsOutcome.ok {
            outLines.append("    ✓ \(dnsOutcome.message)")
        } else {
            errLines.append("[!] \(dnsOutcome.message)")
            return result(1)
        }

        if !(engineProc.running && engineReady && singboxProc.running && utunReady) {
            errLines.append("[!] PF Kill-Switch is active, but one or more tunnel daemons failed to start.")
            return result(1)
        }

        do { try ServerStore.confirmApplied(serverStore, paths: paths) }
        catch {
            errLines.append("[!] Could not confirm the applied server revision")
            return result(1)
        }
        let ePid = engineProc.pid.map(String.init) ?? "None"
        let sPid = singboxProc.pid.map(String.init) ?? "None"
        outLines.append("")
        outLines.append("🛡️  Nukero fail-closed protection enabled (\(spec.title) PID \(ePid), sing-box PID \(sPid), utun99 active).")
        outLines.append("")
        return result(0)
    }

    // MARK: - `nukero off`

    public static func turnOff(
        paths: NukeroPaths = .system,
        runner: CommandRunner = BoundedProcess(),
        isRoot: Bool = (geteuid() == 0),
        sleepFn: SleepFn = defaultSleep
    ) -> LifecycleOutput {
        guard isRoot else {
            return LifecycleOutput(
                exitCode: 1,
                stderr: "[!] 'nukero off' requires root privileges. Run: sudo nukero off"
            )
        }

        let problems: [String]
        var outLines: [String]
        var errLines: [String]

        do {
            let outcome = try StateLock.withLock(timeout: 15.0, paths: paths) { () -> ([String], [String], [String]) in
                PauseStateStore.clearPauseState(paths: paths, killWatcher: true, runner: runner)
                try DesiredState.write(.off, paths: paths)
                Launchctl.setServiceEnabled("system/com.nukero.pf", enabled: false, runner: runner)
                Launchctl.setServiceEnabled("system/com.nukero.singbox", enabled: false, runner: runner)
                for svc in allEngineServices(paths: paths) {
                    Launchctl.setServiceEnabled(svc, enabled: false, runner: runner)
                }
                return disableProtectionCore(quiet: false, paths: paths, runner: runner, sleepFn: sleepFn)
            }
            problems = outcome.0
            outLines = outcome.1
            errLines = outcome.2
        } catch {
            return LifecycleOutput(
                exitCode: 1,
                stderr: "[!] \(SecretRedactor.redact("\(error)"))"
            )
        }

        if !problems.isEmpty {
            for problem in problems {
                errLines.append("    - \(problem)")
            }
            // Last line starts with [!]: the app shows exactly this line to the user.
            errLines.append("[!] Protection is not fully disabled: \(problems[0]). Retry turning protection off.")
            return LifecycleOutput(
                exitCode: 1,
                stdout: outLines.joined(separator: "\n"),
                stderr: errLines.joined(separator: "\n")
            )
        }

        outLines.append("")
        outLines.append("✅ Direct internet access restored. Captive portal login is now possible.")
        outLines.append("Run 'sudo nukero on' to re-enable fail-closed protection.")
        outLines.append("")
        return LifecycleOutput(
            exitCode: 0,
            stdout: outLines.joined(separator: "\n"),
            stderr: errLines.joined(separator: "\n")
        )
    }

    // MARK: - `nukero dns-sync`

    public static func dnsSync(
        paths: NukeroPaths = .system,
        runner: CommandRunner = BoundedProcess(),
        isRoot: Bool = (geteuid() == 0)
    ) -> LifecycleOutput {
        guard isRoot else {
            return LifecycleOutput(exitCode: 1, stderr: jsonError("dns-sync requires root"))
        }

        do {
            return try StateLock.withLock(timeout: 15.0, paths: paths) {
                guard DesiredState.read(paths: paths) == .on else {
                    return LifecycleOutput(
                        exitCode: 0,
                        stdout: encodeJSON(.object([
                            "status": .string("skipped"),
                            "message": .string("Protection is not active"),
                        ]))
                    )
                }
                let pfInfo = PFControl.getStatus(paths: paths, runner: runner)
                let sbProc = DaemonStatusReader.getSingboxProcessStatus(runner: runner)
                if !(pfInfo.enabled && pfInfo.anchorLoaded && sbProc.running) {
                    return LifecycleOutput(
                        exitCode: 0,
                        stdout: encodeJSON(.object([
                            "status": .string("skipped"),
                            "message": .string("Protection is not active"),
                        ]))
                    )
                }

                let dns = SystemDNS(
                    runner: runner,
                    managedServer: NukeroConstants.managedDNSServer,
                    backupPath: paths.dnsBackupPath
                )
                let outcome = dns.sync()
                if outcome.ok {
                    return LifecycleOutput(
                        exitCode: 0,
                        stdout: encodeJSON(.object([
                            "status": .string("ok"),
                            "message": .string(outcome.message),
                        ]))
                    )
                }
                return LifecycleOutput(exitCode: 1, stderr: jsonError(outcome.message))
            }
        } catch {
            return LifecycleOutput(exitCode: 1, stderr: jsonError("\(error)"))
        }
    }

    // MARK: - Kill-switch self-heal (nukero-netwatch)

    /// Outcome of `ensureKillSwitchArmed`.
    public enum KillSwitchRearmResult: Equatable, Sendable {
        /// The kill-switch was already in force; nothing was touched.
        case armed
        /// It was disarmed (what was missing is listed) and is in force again.
        case rearmed([KillSwitchHealth.Missing])
        /// Protection is not wanted right now (`desired_state` is not `on`, or a captive pause owns PF).
        case notWanted
        /// `pfctl` could not be read; nothing was changed.
        case unknown(String)
        /// Re-arming was tried and the kill-switch is still not in force.
        case failed(String)
    }

    /// Re-arms the PF kill-switch when protection is wanted but something outside Nukero disarmed it
    /// (`pfctl -d`, a flushed anchor, `/etc/pf.conf` reloaded without the anchor line).
    ///
    /// Runs under `StateLock` and decides again inside it, so a concurrent `nukero off` or captive pause
    /// is never undone: `desired_state` must read exactly `on` (a missing file is not a wish) and no
    /// pause file may exist (`resume-if-expired` owns an expired pause). Lock order stays
    /// state lock -> PF lock. After a re-arm the stale direct states on physical interfaces are killed,
    /// as in `turnOnLocked`, so connections opened while PF was down do not keep flowing.
    public static func ensureKillSwitchArmed(
        paths: NukeroPaths = .system,
        runner: CommandRunner = BoundedProcess()
    ) -> KillSwitchRearmResult {
        do {
            return try StateLock.withLock(timeout: 15.0, paths: paths) {
                let fm = FileManager.default
                let desired = (try? String(contentsOfFile: paths.desiredStatePath, encoding: .utf8))?
                    .trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
                guard desired == "on",
                      !fm.fileExists(atPath: paths.pauseTokenFile),
                      !fm.fileExists(atPath: paths.pauseUntilFile) else {
                    return .notWanted
                }

                let missing: [KillSwitchHealth.Missing]
                switch PFControl.killSwitchHealth(runner: runner) {
                case .armed:
                    return .armed
                case .unknown(let detail):
                    return .unknown(detail)
                case .disarmed(let what):
                    missing = what
                }

                LogRotation.rotateDaemonLogIfNeeded(path: paths.logPfPath)
                let resPF = runner.run(paths.pfBootScriptPath, ["on", "--no-dns-sync"], timeout: 15.0)
                guard resPF.succeeded else {
                    if resPF.timedOut {
                        return .failed("nukero-pf-boot.sh timed out after 15s")
                    }
                    let errTrim = resPF.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                    let outTrim = resPF.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                    return .failed(!errTrim.isEmpty ? errTrim : (!outTrim.isEmpty ? outTrim : "nukero-pf-boot.sh exit \(resPF.status)"))
                }
                PFControl.killNonTunnelPFStates(runner: runner)

                switch PFControl.killSwitchHealth(runner: runner) {
                case .armed:
                    return .rearmed(missing)
                case .disarmed(let still):
                    return .failed("still missing after re-arm: \(still.map(\.rawValue).joined(separator: ", "))")
                case .unknown(let detail):
                    return .failed("cannot verify re-arm: \(detail)")
                }
            }
        } catch {
            return .unknown(SecretRedactor.redact("\(error)"))
        }
    }

    // MARK: - `nukero resume-if-expired`

    public static func resumeIfExpired(
        paths: NukeroPaths = .system,
        runner: CommandRunner = BoundedProcess(),
        prober: BypassProbing? = nil,
        isRoot: Bool = (geteuid() == 0),
        portChecker: PortChecker = IPProbes.checkPortListening,
        nowProvider: NowProvider = defaultNow,
        sleepFn: SleepFn = defaultSleep
    ) -> LifecycleOutput {
        guard isRoot else {
            return LifecycleOutput(exitCode: 1, stderr: jsonError("resume-if-expired requires root"))
        }

        do {
            return try StateLock.withLock(timeout: 15.0, paths: paths) {
                guard let targetTs = PauseStateStore.readPauseUntil(paths: paths) else {
                    return LifecycleOutput(
                        exitCode: 0,
                        stdout: encodeJSON(.object([
                            "status": .string("noop"),
                            "reason": .string("no_pause"),
                        ]))
                    )
                }

                let now = nowProvider()
                if now >= TimeInterval(targetTs) {
                    PauseStateStore.clearPauseState(paths: paths, killWatcher: true, runner: runner)
                    let onOut = turnOnLocked(
                        force: false,
                        paths: paths,
                        runner: runner,
                        prober: prober,
                        portChecker: portChecker,
                        sleepFn: sleepFn
                    )
                    if onOut.exitCode == 0 {
                        UserNotify.send(
                            title: "🛡️ Nukero",
                            message: "Защита автоматически восстановлена после паузы.",
                            runner: runner
                        )
                    }
                    return onOut
                }

                let remaining = max(0, Int(TimeInterval(targetTs) - now))
                return LifecycleOutput(
                    exitCode: 0,
                    stdout: encodeJSON(.object([
                        "status": .string("waiting"),
                        "pauseUntil": .int(Int64(targetTs)),
                        "remaining": .int(Int64(remaining)),
                    ]))
                )
            }
        } catch {
            return LifecycleOutput(exitCode: 1, stderr: jsonError("\(error)"))
        }
    }

    // MARK: - `nukero pause <seconds>` & `pause-watcher` (ADR 0002)

    private static func randomHexToken(byteCount: Int = 16) -> String {
        var bytes = [UInt8](repeating: 0, count: byteCount)
        arc4random_buf(&bytes, byteCount)
        return bytes.map { String(format: "%02x", $0) }.joined()
    }

    /// Stop sing-box & both upstream engines, switch PF anchor to captive profile (keeping GID 888/889/890 blocked), restore DNS.
    private static func enterCaptivePortalMode(
        paths: NukeroPaths,
        runner: CommandRunner,
        sleepFn: SleepFn
    ) -> (ok: Bool, error: String) {
        // A failed restore must never leave the captive PF profile without a resume timer.
        let dns = SystemDNS(
            runner: runner,
            managedServer: NukeroConstants.managedDNSServer,
            backupPath: paths.dnsBackupPath
        )
        let restored = dns.restore()
        guard restored.ok else {
            if DesiredState.read(paths: paths) == .on { _ = dns.sync() }
            return (false, restored.message)
        }
        let services = ["system/com.nukero.singbox"] + allEngineServices(paths: paths)
        for svc in services {
            _ = runner.run(Launchctl.binary, ["bootout", svc], timeout: 15.0)
        }
        sleepFn(0.3)

        let procNames = ["nukero-singbox"] + UpstreamEngineKind.allCases.map {
            UpstreamEngineRegistry.spec(for: $0, paths: paths).processName
        }
        for procName in procNames {
            _ = runner.run("/usr/bin/pkill", ["-9", "-x", procName], timeout: 5.0)
        }

        let resPF = runner.run(paths.pfBootScriptPath, ["captive"], timeout: 15.0)
        if !resPF.succeeded {
            let detail: String
            if resPF.timedOut {
                detail = "captive PF load timed out after 15s"
            } else {
                let errTrim = resPF.stderr.trimmingCharacters(in: .whitespacesAndNewlines)
                let outTrim = resPF.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
                detail = !errTrim.isEmpty ? errTrim : (!outTrim.isEmpty ? outTrim : "captive PF load failed")
            }
            return (false, "Fail-closed: could not enter Captive Portal PF mode (\(detail))")
        }

        return (true, "")
    }

    /// Temporarily disable protection for `seconds` (60..3600) using `nukero-netwatch` as the sole
    /// auto-resume watcher (ADR 0002). Fail-closed: refuses to enter captive mode if `com.nukero.netwatch`
    /// cannot be verified running, and rolls back if it stops during setup.
    public static func pause(
        seconds: Int,
        paths: NukeroPaths = .system,
        runner: CommandRunner = BoundedProcess(),
        prober: BypassProbing? = nil,
        isRoot: Bool = (geteuid() == 0),
        portChecker: PortChecker = IPProbes.checkPortListening,
        nowProvider: NowProvider = defaultNow,
        sleepFn: SleepFn = defaultSleep
    ) -> LifecycleOutput {
        guard isRoot else {
            return LifecycleOutput(exitCode: 1, stderr: jsonError("pause requires root privileges"))
        }
        guard (60...3600).contains(seconds) else {
            return LifecycleOutput(exitCode: 1, stderr: jsonError("Pause duration must be between 60 and 3600 seconds"))
        }

        do {
            return try StateLock.withLock(timeout: 15.0, paths: paths) {
                var nwStatus = DaemonStatusReader.getNetwatchProcessStatus(runner: runner)
                if !nwStatus.running {
                    Launchctl.setServiceEnabled("system/com.nukero.netwatch", enabled: true, runner: runner)
                    _ = Launchctl.startOrRestart(
                        service: "system/com.nukero.netwatch",
                        plistPath: "/Library/LaunchDaemons/com.nukero.netwatch.plist",
                        runner: runner
                    )
                    sleepFn(0.3)
                    nwStatus = DaemonStatusReader.getNetwatchProcessStatus(runner: runner)
                }
                guard nwStatus.running else {
                    return LifecycleOutput(
                        exitCode: 1,
                        stderr: jsonError("Fail-closed: nukero-netwatch daemon is not running; cannot start captive pause without auto-resume timer")
                    )
                }

                let captiveRes = enterCaptivePortalMode(paths: paths, runner: runner, sleepFn: sleepFn)
                if !captiveRes.ok {
                    return LifecycleOutput(exitCode: 1, stderr: jsonError(captiveRes.error))
                }

                // The captive profile is open: without both files nothing would end the pause.
                func rollBack(_ reason: String) -> LifecycleOutput {
                    PauseStateStore.clearPauseState(paths: paths, killWatcher: true, runner: runner)
                    let restored = turnOnLocked(
                        force: true,
                        paths: paths,
                        runner: runner,
                        prober: prober,
                        portChecker: portChecker,
                        sleepFn: sleepFn
                    )
                    let outcome = restored.exitCode == 0 ? "protection restored" : "protection could not be fully restored"
                    return LifecycleOutput(exitCode: 1, stderr: jsonError("Fail-closed: \(reason); \(outcome)"))
                }

                let pauseUntil = Int(nowProvider()) + seconds
                let pauseToken = randomHexToken(byteCount: 16)
                do {
                    try AtomicFile.writeText("\(pauseUntil)\n", to: paths.pauseUntilFile, mode: 0o644)
                    try AtomicFile.writeText("\(pauseToken)\n", to: paths.pauseTokenFile, mode: 0o644)
                } catch {
                    return rollBack("could not save the pause timer (\(error))")
                }
                // ADR 0002: never create pause_watcher.pid; clean up any stale legacy PID file.
                if FileManager.default.fileExists(atPath: paths.pauseWatcherPidFile) {
                    try? FileManager.default.removeItem(atPath: paths.pauseWatcherPidFile)
                }

                // Post-verify netwatch is still running; rollback fail-closed if it died.
                let postStatus = DaemonStatusReader.getNetwatchProcessStatus(runner: runner)
                if !postStatus.running {
                    return rollBack("nukero-netwatch stopped during pause setup")
                }

                let watcherPidVal: JSONValue = postStatus.pid.map { .int(Int64($0)) } ?? .null
                return LifecycleOutput(
                    exitCode: 0,
                    stdout: encodeJSON(.object([
                        "status": .string("ok"),
                        "pauseUntil": .int(Int64(pauseUntil)),
                        "seconds": .int(Int64(seconds)),
                        "watcherPid": watcherPidVal,
                    ]))
                )
            }
        } catch {
            return LifecycleOutput(exitCode: 1, stderr: jsonError("\(error)"))
        }
    }

    /// No-op stub for `nukero pause-watcher` (ADR 0002: `nukero-netwatch` owns the pause timer).
    public static func pauseWatcherNoop() -> LifecycleOutput {
        LifecycleOutput(exitCode: 0)
    }
}
