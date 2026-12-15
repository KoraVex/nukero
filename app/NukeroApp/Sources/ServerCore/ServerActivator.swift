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
    public struct ActivationResult: Equatable, Sendable {
        public let ok: Bool
        public let message: String
    }

    public static func activate(
        serverId: String,
        paths: NukeroPaths = .system,
        storePath: String? = nil,
        runner: CommandRunner = BoundedProcess(),
        prober: BypassProbing? = nil,
        pollIntervalSec: TimeInterval = 0.5
    ) -> ActivationResult {
        let resolvedProber = prober ?? BypassProbeClient(paths: paths, runner: runner)
        var store = ServerStore.load(paths: paths, storePath: storePath, prober: resolvedProber)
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

        // Step 1: Validate new engine configuration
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
            if let cfg = awgDaemonConfig {
                let (ok, err) = AWGConfig.validateDaemonConfig(cfg, paths: paths, runner: runner)
                if !ok {
                    return ActivationResult(ok: false, message: "AmneziaWG validation failed: \(err)")
                }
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
                let cfg = XrayConfigBuilder.prepareForDaemon(raw, paths: paths)
                xrayConfig = cfg
                let (ok, err) = XrayConfigBuilder.validateConfig(cfg, paths: paths, runner: runner)
                if !ok {
                    return ActivationResult(ok: false, message: "Xray syntax validation failed: \(err)")
                }
            }
        }

        func writeEngineConfig() throws {
            if let awgDaemonConfig {
                let data = try JSONValue.object(awgDaemonConfig).encodeData(pretty: true, sortedKeys: false)
                try AtomicFile.write(data, to: paths.awgConfPath, mode: 0o640, groupName: "nukero-proxy")
            } else if let xrayConfig {
                let prepared = XrayConfigBuilder.prepareForDaemon(xrayConfig, paths: paths)
                let data = try JSONValue.object(prepared).encodeData(pretty: true, sortedKeys: false)
                try AtomicFile.write(data, to: paths.xrayConfPath, mode: 0o640, groupName: "nukero-proxy")
            }
        }

        // Step 2: Validate new sing-box configuration
        let (currentRules, _) = SingBoxBuilder.readRules(paths: paths, createIfMissing: false)
        let updatedSB: JSONValue
        let updatedSBData: Data
        do {
            updatedSB = try SingBoxBuilder.buildConfig(rules: currentRules, relayIPs: resolvedIPs, paths: paths)
            updatedSBData = try updatedSB.encodeData(pretty: true, sortedKeys: false)
        } catch {
            return ActivationResult(ok: false, message: "Sing-box config generation failed: \(error)")
        }

        do {
            let handle = try PrivateValidationDir.create(prefix: "singbox_val_", data: updatedSBData, paths: paths)
            defer { handle.cleanup() }
            let (sbOk, sbErr) = SingBoxBuilder.validateConfigFile(configPath: handle.filePath, paths: paths, runner: runner)
            if !sbOk {
                return ActivationResult(ok: false, message: "Sing-box validation failed: \(sbErr)")
            }
        } catch {
            return ActivationResult(ok: false, message: "Sing-box validation failed: \(error)")
        }

        let desired = DesiredState.read(paths: paths)
        let sbProc = DaemonStatusReader.getSingboxProcessStatus(runner: runner)
        let pfInfo = PFControl.getStatus(paths: paths, runner: runner)
        let captiveActive = PauseStateStore.isCaptivePauseActive(paths: paths)
        let vpnActive = (!captiveActive) && (desired != .off) && (sbProc.running || pfInfo.anchorLoaded)

        let serverName = server["name"]?.stringValue ?? "Unnamed"

        // Offline activation: update configs & active_server.json without kickstarting daemons
        if !vpnActive {
            do {
                let portRange = RelayEndpointResolver.extractPortRange(from: servers[egressIdx].objectValue ?? server)
                let egRes = PFEgress.apply(ips: resolvedIPs, port: String(port), udpPortRange: portRange, file: paths.pfEgressFile, load: false, runner: runner)
                if !egRes.ok {
                    return ActivationResult(ok: false, message: "Failed saving offline server configuration: \(egRes.message)")
                }
                try writeEngineConfig()
                try AtomicFile.write(updatedSBData, to: paths.singboxConfPath, mode: 0o600)
                store["activeId"] = .string(serverId)
                try ServerStore.save(store, paths: paths, storePath: storePath)
                try? FileManager.default.removeItem(atPath: paths.needsReconnectPath)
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

        func rollback() {
            if let prevXrayData {
                try? AtomicFile.write(prevXrayData, to: paths.xrayConfPath, mode: 0o640, groupName: "nukero-proxy")
            }
            if let prevAWGData {
                try? AtomicFile.write(prevAWGData, to: paths.awgConfPath, mode: 0o640, groupName: "nukero-proxy")
            }
            if let prevSBData {
                try? AtomicFile.write(prevSBData, to: paths.singboxConfPath, mode: 0o600)
            }
            if let prevEgressData {
                try? AtomicFile.write(prevEgressData, to: paths.pfEgressFile, mode: 0o644)
                _ = runner.run("/sbin/pfctl", ["-a", "nukero/egress", "-f", paths.pfEgressFile], timeout: 10.0)
            } else if fm.fileExists(atPath: paths.pfEgressFile) {
                try? fm.removeItem(atPath: paths.pfEgressFile)
                _ = runner.run("/sbin/pfctl", ["-a", "nukero/egress", "-F", "all"], timeout: 10.0)
            }
            store["activeId"] = .string(prevActiveId)
            try? ServerStore.save(store, paths: paths, storePath: storePath)
            if daemonsRestarted {
                _ = UpstreamEngineRegistry.startEngine(prevEngine, timeout: 10.0, paths: paths, runner: runner)
                _ = Launchctl.startOrRestart(
                    service: "system/com.nukero.singbox",
                    plistPath: "/Library/LaunchDaemons/com.nukero.singbox.plist",
                    timeout: 10.0,
                    runner: runner
                )
            }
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
                rollback()
                return ActivationResult(ok: false, message: "Failed updating PF sub-anchor nukero/egress: \(egRes.message)")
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
            _ = UpstreamEngineRegistry.startEngine(engine, timeout: 10.0, paths: paths, runner: runner)
            _ = Launchctl.startOrRestart(
                service: "system/com.nukero.singbox",
                plistPath: "/Library/LaunchDaemons/com.nukero.singbox.plist",
                timeout: 10.0,
                runner: runner
            )

            // 5. Monitor stability (6s Xray / 8s AWG + fresh handshake)
            var daemonsOK = false
            var lastFailures: [String] = []
            let maxAttempts = (engine == .amneziaWG) ? 16 : 12
            for _ in 0..<maxAttempts {
                if pollIntervalSec > 0 {
                    Thread.sleep(forTimeInterval: pollIntervalSec)
                }
                let sStat = DaemonStatusReader.getSingboxProcessStatus(runner: runner)
                let pSocks = IPProbes.checkPortListening(host: NukeroConstants.loopbackHost, port: NukeroConstants.socksPort, timeout: 0.3)
                let pHttp = IPProbes.checkPortListening(host: NukeroConstants.loopbackHost, port: NukeroConstants.httpProxyPort, timeout: 0.3)
                let uStat = DaemonStatusReader.getUtunStatus(runner: runner)
                lastFailures = []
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
                if !pSocks { lastFailures.append("127.0.0.1:18088 closed") }
                if !pHttp { lastFailures.append("127.0.0.1:18089 closed") }
                if !uStat.active { lastFailures.append("utun99 inactive") }
                if lastFailures.isEmpty {
                    daemonsOK = true
                    break
                }
            }

            if !daemonsOK {
                rollback()
                let detail = lastFailures.isEmpty ? "health check failed" : lastFailures.joined(separator: ", ")
                return ActivationResult(
                    ok: false,
                    message: "Daemons failed health check after activation (\(detail)). Rollback successfully performed."
                )
            }

            let dns = SystemDNS(
                runner: runner,
                managedServer: NukeroConstants.managedDNSServer,
                backupPath: paths.dnsBackupPath
            )
            dns.flushCache()
            try? FileManager.default.removeItem(atPath: paths.needsReconnectPath)
            return ActivationResult(ok: true, message: "Server '\(serverName)' successfully activated")
        } catch {
            rollback()
            return ActivationResult(ok: false, message: "Failed applying server configuration: \(error)")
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
