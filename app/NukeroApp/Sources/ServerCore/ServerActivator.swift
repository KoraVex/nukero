import BypassProbeCore
import CoreRuntime
import Darwin
import Foundation
import RoutingCore
import StateCore
import SysNetCore
import NukeroSchema

/// Atomic server activation (engine config + sing-box + PF egress + daemon restart with full rollback)
/// and `awg.json` endpoint syncing.
public enum ServerActivator {
    /// What a failed online activation left behind. `restored`: every rollback step succeeded.
    /// `recovering`: some step failed — the kill-switch (PF) stays armed, so nothing leaks, but the
    /// previous server is not confirmed running; the daemon watchdog / netwatch keep repairing it.
    public enum RollbackOutcome: Equatable, Sendable {
        case restored
        case recovering(failedSteps: [String])
    }

    public struct ActivationResult: Equatable, Sendable {
        public let ok: Bool
        public let message: String
        public let rollback: RollbackOutcome?

        public init(ok: Bool, message: String, rollback: RollbackOutcome? = nil) {
            self.ok = ok
            self.message = message
            self.rollback = rollback
        }
    }

    public struct RollbackSnapshot: Sendable {
        public var prevXrayData: Data?
        public var prevAWGData: Data?
        public var prevSBData: Data?
        public var prevEgressData: Data?
        public var prevActiveId: String
        public var prevEngine: UpstreamEngineKind
        public var daemonsRestarted: Bool

        public init(prevXrayData: Data?, prevAWGData: Data?, prevSBData: Data?, prevEgressData: Data?,
                    prevActiveId: String, prevEngine: UpstreamEngineKind, daemonsRestarted: Bool) {
            self.prevXrayData = prevXrayData
            self.prevAWGData = prevAWGData
            self.prevSBData = prevSBData
            self.prevEgressData = prevEgressData
            self.prevActiveId = prevActiveId
            self.prevEngine = prevEngine
            self.daemonsRestarted = daemonsRestarted
        }
    }

    public static func rollbackOutcome(failedSteps: [String]) -> RollbackOutcome {
        failedSteps.isEmpty ? .restored : .recovering(failedSteps: failedSteps)
    }

    public static func rollbackMessage(base: String, outcome: RollbackOutcome) -> String {
        switch outcome {
        case .restored:
            return "\(base). Rollback successfully performed."
        case .recovering(let steps):
            return "\(base). Rollback incomplete (\(steps.joined(separator: ", "))): protection is recovering — "
                + "the kill-switch stays armed and the previous server is being restored."
        }
    }

    /// Restores the files, PF egress anchor, store and daemons as they were before the activation.
    /// Every step is attempted even if an earlier one failed; the names of the failed steps are returned.
    public static func rollbackActivation(
        _ snap: RollbackSnapshot,
        store: [String: JSONValue],
        storePath: String?,
        paths: NukeroPaths,
        runner: CommandRunner
    ) -> [String] {
        var failed: [String] = []
        let fm = FileManager.default
        func attempt(_ name: String, _ body: () throws -> Void) {
            do { try body() } catch { failed.append(name) }
        }
        if let data = snap.prevXrayData {
            attempt("xray.json") { try AtomicFile.write(data, to: paths.xrayConfPath, mode: 0o640, groupName: "nukero-proxy") }
        }
        if let data = snap.prevAWGData {
            attempt("awg.json") { try AtomicFile.write(data, to: paths.awgConfPath, mode: 0o640, groupName: "nukero-proxy") }
        }
        if let data = snap.prevSBData {
            attempt("sing-box.json") { try AtomicFile.write(data, to: paths.singboxConfPath, mode: 0o600) }
        }
        if let data = snap.prevEgressData {
            var written = true
            do { try AtomicFile.write(data, to: paths.pfEgressFile, mode: 0o644) } catch {
                written = false
                failed.append("pf egress file")
            }
            if written {
                let res = runner.run("/sbin/pfctl", ["-a", "nukero/egress", "-f", paths.pfEgressFile], timeout: 10.0)
                if !res.succeeded { failed.append("pf egress load") }
            }
        } else if fm.fileExists(atPath: paths.pfEgressFile) {
            do {
                try fm.removeItem(atPath: paths.pfEgressFile)
                let res = runner.run("/sbin/pfctl", ["-a", "nukero/egress", "-F", "all"], timeout: 10.0)
                if !res.succeeded { failed.append("pf egress flush") }
            } catch {
                failed.append("pf egress file")
            }
        }
        var restoredStore = store
        restoredStore["activeId"] = .string(snap.prevActiveId)
        attempt("server store") { try ServerStore.save(restoredStore, paths: paths, storePath: storePath) }
        if snap.daemonsRestarted {
            let engine = UpstreamEngineRegistry.startEngine(snap.prevEngine, timeout: 10.0, paths: paths, runner: runner)
            if !engine.ok { failed.append("engine restart") }
            let sb = Launchctl.startOrRestart(
                service: "system/com.nukero.singbox",
                plistPath: "/Library/LaunchDaemons/com.nukero.singbox.plist",
                timeout: 10.0,
                runner: runner
            )
            if !sb.ok { failed.append("sing-box restart") }
        }
        return failed
    }

    public static func activate(
        serverId: String,
        paths: NukeroPaths = .system,
        storePath: String? = nil,
        runner: CommandRunner = BoundedProcess(),
        prober: BypassProbing? = nil,
        pollIntervalSec: TimeInterval = 0.5,
        preparingStartup: Bool = false
    ) -> ActivationResult {
        let resolvedProber = prober ?? BypassProbeClient(paths: paths, runner: runner)
        guard var store = try? ServerStore.load(paths: paths, storePath: storePath) else {
            return ActivationResult(ok: false, message: ServerStore.readFailure)
        }
        var servers = store["servers"]?.arrayValue ?? []

        guard let serverIdx = servers.firstIndex(where: { $0.objectValue?["id"]?.stringValue == serverId }),
              let server = servers[serverIdx].objectValue else {
            return ActivationResult(ok: false, message: "Server profile '\(serverId)' not found in store")
        }

        let engine = UpstreamEngineRegistry.engineForServer(.object(server))
        var relayServer: [String: JSONValue]? = nil
        var relayIdx: Int? = nil

        if let rawRelayId = server["relayServerId"]?.stringValue {
            let relayId = rawRelayId.trimmingCharacters(in: .whitespacesAndNewlines)
            if !relayId.isEmpty {
                if engine != .xray {
                    return ActivationResult(ok: false, message: "Chained relay is only supported for Xray server profiles")
                }
                if relayId == serverId {
                    return ActivationResult(ok: false, message: "Server profile cannot chain through itself")
                }
                guard let rIdx = servers.firstIndex(where: { $0.objectValue?["id"]?.stringValue == relayId }),
                      let rSrv = servers[rIdx].objectValue else {
                    return ActivationResult(ok: false, message: "Relay server '\(relayId)' not found in store")
                }
                if UpstreamEngineRegistry.engineForServer(.object(rSrv)) != .xray {
                    return ActivationResult(ok: false, message: "Relay server must be an Xray profile")
                }
                if let nested = rSrv["relayServerId"]?.stringValue, !nested.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return ActivationResult(ok: false, message: "Multi-hop relay chains are not supported")
                }
                relayServer = rSrv
                relayIdx = rIdx
            }
        }

        let egressServer = relayServer ?? server
        let host = (egressServer["host"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !host.isEmpty else {
            return ActivationResult(ok: false, message: "Server profile has invalid empty host address")
        }
        let port = egressServer["port"]?.intValue ?? 443

        let resolvedIPs = resolvedProber.resolveIPv4DirectViaGID890(hostname: host)
        guard !resolvedIPs.isEmpty else {
            return ActivationResult(ok: false, message: "Failed to resolve host '\(host)' to any IPv4 address via GID 890 direct DNS")
        }

        // Persist resolvedIps on egressServer in store
        let egressIdx = relayIdx ?? serverIdx
        if var updatedEgress = servers[egressIdx].objectValue {
            updatedEgress["resolvedIps"] = .array(resolvedIPs.map(JSONValue.string))
            servers[egressIdx] = .object(updatedEgress)
            store["servers"] = .array(servers)
        }

        let prevActiveId = store["activeId"]?.stringValue ?? ""
        let prevServer = RelayEndpointResolver.findServerById(store: store, serverId: prevActiveId)
        let prevEngine: UpstreamEngineKind = prevServer.map { UpstreamEngineRegistry.engineForServer(.object($0)) } ?? .xray

        // Step 1 & Step 2: Build engine & sing-box configs, then validate them (in parallel when live).
        var xrayConfig: [String: JSONValue]? = nil
        var awgDaemonConfig: [String: JSONValue]? = nil

        if engine == .amneziaWG {
            guard let awgProfileCfg = server["awgConfig"]?.objectValue else {
                return ActivationResult(ok: false, message: "Server profile does not contain valid awgConfig")
            }
            do {
                awgDaemonConfig = try AWGConfig.buildDaemonConfig(
                    awgConfig: awgProfileCfg,
                    endpointIP: resolvedIPs[0],
                    paths: paths
                )
            } catch {
                return ActivationResult(ok: false, message: "AmneziaWG configuration is invalid: \(error)")
            }
        } else {
            guard let baseXray = server["xrayConfig"]?.objectValue else {
                return ActivationResult(ok: false, message: "Server profile does not contain valid xrayConfig")
            }
            if let relayServer {
                guard let relayXray = relayServer["xrayConfig"]?.objectValue else {
                    return ActivationResult(ok: false, message: "Relay server profile does not contain valid xrayConfig")
                }
                do {
                    xrayConfig = try XrayConfigBuilder.buildChainedConfig(exitConfig: baseXray, relayConfig: relayXray)
                } catch {
                    return ActivationResult(ok: false, message: "Failed building chained Xray config: \(error)")
                }
            } else {
                xrayConfig = baseXray
            }
            if let raw = xrayConfig {
                // Validate exactly what will be written to xray.json.
                xrayConfig = XrayConfigBuilder.prepareForDaemon(raw, paths: paths)
            }
        }

        let (currentRules, _) = SingBoxBuilder.readRules(paths: paths, createIfMissing: false)
        let updatedSB: JSONValue
        let updatedSBData: Data
        do {
            updatedSB = try SingBoxBuilder.buildConfig(rules: currentRules, relayIPs: resolvedIPs, paths: paths)
            updatedSBData = try updatedSB.encodeData(pretty: true, sortedKeys: false)
        } catch {
            return ActivationResult(ok: false, message: "Sing-box config generation failed: \(error)")
        }

        func validateEngine() -> String? {
            if let cfg = awgDaemonConfig {
                let (ok, err) = AWGConfig.validateDaemonConfig(cfg, paths: paths, runner: runner)
                if !ok { return "AmneziaWG validation failed: \(err)" }
            } else if let cfg = xrayConfig {
                let (ok, err) = XrayConfigBuilder.validateConfig(cfg, paths: paths, runner: runner)
                if !ok { return "Xray syntax validation failed: \(err)" }
            }
            return nil
        }

        func validateSingBox() -> String? {
            do {
                let handle = try PrivateValidationDir.create(prefix: "singbox_val_", data: updatedSBData, paths: paths)
                defer { handle.cleanup() }
                let (sbOk, sbErr) = SingBoxBuilder.validateConfigFile(configPath: handle.filePath, paths: paths, runner: runner)
                if !sbOk { return "Sing-box validation failed: \(sbErr)" }
                return nil
            } catch {
                return "Sing-box validation failed: \(error)"
            }
        }

        if runner is BoundedProcess {
            let group = DispatchGroup()
            let queue = DispatchQueue.global(qos: .userInitiated)
            var engineErr: String? = nil
            var sbErr: String? = nil
            group.enter(); queue.async { engineErr = validateEngine(); group.leave() }
            group.enter(); queue.async { sbErr = validateSingBox(); group.leave() }
            group.wait()
            if let engineErr { return ActivationResult(ok: false, message: engineErr) }
            if let sbErr { return ActivationResult(ok: false, message: sbErr) }
        } else {
            if let engineErr = validateEngine() { return ActivationResult(ok: false, message: engineErr) }
            if let sbErr = validateSingBox() { return ActivationResult(ok: false, message: sbErr) }
        }

        func writeEngineConfig() throws {
            if let awgDaemonConfig {
                let data = try JSONValue.object(awgDaemonConfig).encodeData(pretty: true, sortedKeys: false)
                try AtomicFile.write(data, to: paths.awgConfPath, mode: 0o640, groupName: "nukero-proxy")
            } else if let xrayConfig {
                let data = try JSONValue.object(xrayConfig).encodeData(pretty: true, sortedKeys: false)
                try AtomicFile.write(data, to: paths.xrayConfPath, mode: 0o640, groupName: "nukero-proxy")
            }
        }

        let desired = DesiredState.read(paths: paths)
        let captiveActive = PauseStateStore.isCaptivePauseActive(paths: paths)
        let vpnActive: Bool
        if captiveActive || desired == .off {
            vpnActive = false
        } else {
            let sbProc = DaemonStatusReader.getSingboxProcessStatus(runner: runner)
            let anchorLoaded = (runner is BoundedProcess)
                ? PFControl.isAnchorLoaded(runner: runner)
                : PFControl.getStatus(paths: paths, runner: runner).anchorLoaded
            vpnActive = sbProc.running || anchorLoaded
        }

        let serverName = server["name"]?.stringValue ?? "Unnamed"

        // Offline activation: update configs & active_server.json without kickstarting daemons (single ServerStore.save).
        if !vpnActive || preparingStartup {
            do {
                let portRange = RelayEndpointResolver.extractPortRange(from: servers[egressIdx].objectValue ?? server)
                let egRes = PFEgress.apply(ips: resolvedIPs, port: String(port), udpPortRange: portRange, file: paths.pfEgressFile, load: false, runner: runner)
                if !egRes.ok {
                    return ActivationResult(ok: false, message: "Failed saving offline server configuration: \(egRes.message)")
                }
                try writeEngineConfig()
                try AtomicFile.write(updatedSBData, to: paths.singboxConfPath, mode: 0o600)
                store["activeId"] = .string(serverId)
                if !preparingStartup, let pendingRev = store["pendingConfigRevision"]?.stringValue {
                    store["appliedConfigRevision"] = .string(pendingRev)
                    store.removeValue(forKey: "pendingConfigRevision")
                }
                try ServerStore.save(store, paths: paths, storePath: storePath)
                if !preparingStartup, FileManager.default.fileExists(atPath: paths.needsReconnectPath) {
                    try? FileManager.default.removeItem(atPath: paths.needsReconnectPath)
                }
                return ActivationResult(ok: true, message: "Server '\(serverName)' activated (VPN is currently off)")
            } catch {
                return ActivationResult(ok: false, message: "Failed saving offline server configuration: \(error)")
            }
        }

        // Online activation with full rollback
        let fm = FileManager.default
        let prevXrayData = fm.contents(atPath: paths.xrayConfPath)
        let prevAWGData = (engine == .amneziaWG) ? fm.contents(atPath: paths.awgConfPath) : nil
        let prevSBData = fm.contents(atPath: paths.singboxConfPath)
        let prevEgressData = fm.contents(atPath: paths.pfEgressFile)
        var daemonsRestarted = false

        /// Rolls back and returns what is left to recover (see `RollbackOutcome`).
        func rollback() -> RollbackOutcome {
            let failed = rollbackActivation(
                RollbackSnapshot(prevXrayData: prevXrayData, prevAWGData: prevAWGData, prevSBData: prevSBData,
                                 prevEgressData: prevEgressData, prevActiveId: prevActiveId, prevEngine: prevEngine,
                                 daemonsRestarted: daemonsRestarted),
                store: store, storePath: storePath, paths: paths, runner: runner)
            return rollbackOutcome(failedSteps: failed)
        }

        do {
            if let prevXrayData {
                try AtomicFile.write(prevXrayData, to: "\(paths.xrayConfPath).bak", mode: 0o640, groupName: "nukero-proxy")
            }
            if let prevAWGData {
                try AtomicFile.write(prevAWGData, to: "\(paths.awgConfPath).bak", mode: 0o640, groupName: "nukero-proxy")
            }
            if let prevSBData {
                try AtomicFile.write(prevSBData, to: "\(paths.singboxConfPath).bak", mode: 0o600)
            }

            // 1. Update persistent pf.egress.conf & live sub-anchor nukero/egress
            let portRange = RelayEndpointResolver.extractPortRange(from: servers[egressIdx].objectValue ?? server)
            let egRes = PFEgress.apply(ips: resolvedIPs, port: String(port), udpPortRange: portRange, file: paths.pfEgressFile, load: true, runner: runner)
            if !egRes.ok {
                let outcome = rollback()
                return ActivationResult(
                    ok: false,
                    message: rollbackMessage(base: "Failed updating PF sub-anchor nukero/egress: \(egRes.message)", outcome: outcome),
                    rollback: outcome
                )
            }

            // 2. Atomically replace engine config and sing-box.json
            try writeEngineConfig()
            try AtomicFile.write(updatedSBData, to: paths.singboxConfPath, mode: 0o600)

            // 3. Update store & non-sensitive metadata
            store["activeId"] = .string(serverId)
            try ServerStore.save(store, paths: paths, storePath: storePath)

            // 4. Rotate logs & restart daemons
            LogRotation.rotateDaemonLogIfNeeded(path: paths.logSingboxPath)
            daemonsRestarted = true
            let restartStarted = Date().timeIntervalSince1970
            let upstream = UpstreamEngineRegistry.startEngine(engine, timeout: 10.0, paths: paths, runner: runner)
            guard upstream.ok else { throw ServerCoreError.message(upstream.error) }
            let singbox = Launchctl.startOrRestart(
                service: "system/com.nukero.singbox",
                plistPath: "/Library/LaunchDaemons/com.nukero.singbox.plist",
                timeout: 10.0,
                runner: runner
            )

            guard singbox.ok else { throw ServerCoreError.message(singbox.error) }

            // 5. Monitor stability (6s Xray / 8s AWG + fresh handshake) — cheap-first polling
            var daemonsOK = false
            var lastFailures: [String] = []
            let maxAttempts = (engine == .amneziaWG) ? 16 : 12
            for _ in 0..<maxAttempts {
                if pollIntervalSec > 0 {
                    Thread.sleep(forTimeInterval: pollIntervalSec)
                }
                let pSocks = IPProbes.checkPortListening(host: NukeroConstants.loopbackHost, port: NukeroConstants.socksPort, timeout: 0.3)
                let pHttp = IPProbes.checkPortListening(host: NukeroConstants.loopbackHost, port: NukeroConstants.httpProxyPort, timeout: 0.3)
                let uStat = DaemonStatusReader.getUtunStatus(runner: runner)
                lastFailures = []
                if !pSocks { lastFailures.append("127.0.0.1:18088 closed") }
                if !pHttp { lastFailures.append("127.0.0.1:18089 closed") }
                if !uStat.active { lastFailures.append("utun99 inactive") }
                if runner is BoundedProcess && !lastFailures.isEmpty {
                    continue
                }
                let sStat = DaemonStatusReader.getSingboxProcessStatus(runner: runner)
                if engine == .amneziaWG {
                    let aStat = UpstreamEngineRegistry.getEngineProcessStatus(.amneziaWG, paths: paths, runner: runner)
                    if !aStat.running {
                        lastFailures.append("amneziawg stopped")
                    } else {
                        let awgStatus = UpstreamEngineRegistry.readAwgStatus(paths: paths)
                        let lastHS = awgStatus?["lastHandshakeUnix"]?.int64Value ?? 0
                        let fresh = UpstreamEngineRegistry.awgStatusBelongsTo(status: awgStatus, pid: aStat.pid)
                            && (awgStatus?["up"]?.boolValue == true)
                            && lastHS >= Int64(restartStarted) - 1
                        if !fresh {
                            lastFailures.append("no AmneziaWG handshake")
                        }
                    }
                } else if !DaemonStatusReader.getXrayProcessStatus(runner: runner).running {
                    lastFailures.append("xray stopped")
                }
                if !sStat.running { lastFailures.append("sing-box stopped") }
                if lastFailures.isEmpty {
                    daemonsOK = true
                    break
                }
            }

            if !daemonsOK {
                let outcome = rollback()
                let detail = lastFailures.isEmpty ? "health check failed" : lastFailures.joined(separator: ", ")
                return ActivationResult(
                    ok: false,
                    message: rollbackMessage(base: "Daemons failed health check after activation (\(detail))", outcome: outcome),
                    rollback: outcome
                )
            }

            let dns = SystemDNS(
                runner: runner,
                managedServer: NukeroConstants.managedDNSServer,
                backupPath: paths.dnsBackupPath
            )
            dns.flushCache()
            try ServerStore.confirmApplied(store, paths: paths)
            return ActivationResult(ok: true, message: "Server '\(serverName)' successfully activated")
        } catch {
            let outcome = rollback()
            return ActivationResult(
                ok: false,
                message: rollbackMessage(base: "Failed applying server configuration: \(error)", outcome: outcome),
                rollback: outcome
            )
        }
    }

    /// Keep `awg.json` matched to the active AmneziaWG server profile with its endpoint pinned to one of `relayIPs`.
    public static func syncAWGDaemonConfig(
        server: [String: JSONValue],
        relayIPs: [String],
        paths: NukeroPaths = .system,
        runner: CommandRunner = BoundedProcess()
    ) -> (changed: Bool, error: String) {
        guard let awgProfileCfg = server["awgConfig"]?.objectValue else {
            return (false, "Active server profile does not contain valid awgConfig")
        }
        let ips = relayIPs.filter { !$0.isEmpty }
        guard !ips.isEmpty else {
            return (false, "No relay IPv4 address for the AmneziaWG endpoint")
        }

        var currentParsed: JSONValue? = nil
        var currentIP: String? = nil
        if let raw = try? String(contentsOfFile: paths.awgConfPath, encoding: .utf8),
           let parsed = try? JSONValue.parse(string: raw) {
            currentParsed = parsed
            if let obj = parsed.objectValue {
                currentIP = AWGConfig.daemonConfigEndpointIP(obj)
            }
        }
        let targetIP: String
        if let currentIP, ips.contains(currentIP) {
            targetIP = currentIP
        } else {
            targetIP = ips[0]
        }

        let daemonCfg: [String: JSONValue]
        do {
            daemonCfg = try AWGConfig.buildDaemonConfig(awgConfig: awgProfileCfg, endpointIP: targetIP, paths: paths)
        } catch {
            return (false, "AmneziaWG configuration is invalid: \(error)")
        }

        let newValue: JSONValue = .object(daemonCfg)
        if currentParsed == newValue {
            return (false, "")
        }

        guard let newData = try? newValue.encodeData(pretty: true, sortedKeys: true) else {
            return (false, "Failed encoding awg.json")
        }

        let (ok, err) = AWGConfig.validateDaemonConfig(daemonCfg, paths: paths, runner: runner)
        if !ok {
            return (false, "AmneziaWG validation failed: \(err)")
        }
        do {
            try AtomicFile.write(newData, to: paths.awgConfPath, mode: 0o640, groupName: "nukero-proxy")
            return (true, "")
        } catch {
            return (false, "Failed writing awg.json: \(error)")
        }
    }
}
