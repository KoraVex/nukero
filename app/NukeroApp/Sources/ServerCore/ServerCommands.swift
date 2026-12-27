import BypassProbeCore
import CoreRuntime
import Darwin
import Foundation
import RoutingCore
import StateCore
import SysNetCore
import NukeroSchema

/// High-level `nukero server ...` and `nukero internal ...` operations.
public enum ServerCommands {
    public static let activationOrigins: Set<String> = ["user", "failover", "failback"]

    public struct CommandOutput: Equatable {
        public let exitCode: Int32
        public let payload: JSONValue
        public let isError: Bool

        public static func ok(_ payload: JSONValue) -> CommandOutput {
            CommandOutput(exitCode: 0, payload: payload, isError: false)
        }

        public static func error(_ message: String) -> CommandOutput {
            CommandOutput(
                exitCode: 1,
                payload: .object([
                    "status": .string("error"),
                    "message": .string(SecretRedactor.redact(message)),
                ]),
                isError: true
            )
        }
    }

    // MARK: - List

    public static func listServers(
        paths: NukeroPaths = .system
    ) throws -> [JSONValue] {
        let store = try ServerStore.load(paths: paths)
        let activeId = store["activeId"]?.stringValue ?? ""
        let servers = (store["servers"]?.arrayValue ?? []).compactMap { $0.objectValue }
        var byId: [String: [String: JSONValue]] = [:]
        for s in servers {
            if let id = s["id"]?.stringValue {
                byId[id] = s
            }
        }

        var result: [JSONValue] = []
        result.reserveCapacity(servers.count)
        for s in servers {
            let rawRelay = s["relayServerId"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
            let relayIdClean: String? = (rawRelay?.isEmpty == false) ? rawRelay : nil
            let relaySrv = relayIdClean.flatMap { byId[$0] }
            let relayName = relaySrv?["name"]?.stringValue

            let relayIdVal: JSONValue = (relaySrv != nil && relayIdClean != nil) ? .string(relayIdClean ?? "") : .null
            let relayNameVal: JSONValue = (relaySrv != nil && relayName != nil) ? .string(relayName ?? "") : .null
            let rawSubId = s["subscriptionId"]?.stringValue
            let subIdVal: JSONValue = (rawSubId?.isEmpty == false) ? .string(rawSubId ?? "") : .null

            var entry: [String: JSONValue] = [:]
            entry["id"] = .string(s["id"]?.stringValue ?? "")
            entry["name"] = .string(s["name"]?.stringValue ?? "Unnamed")
            entry["protocol"] = .string(s["protocol"]?.stringValue ?? "vless")
            entry["host"] = .string(s["host"]?.stringValue ?? "")
            entry["port"] = .int(Int64(s["port"]?.intValue ?? 443))
            entry["transport"] = .string(s["transport"]?.stringValue ?? "tcp")
            entry["security"] = .string(s["security"]?.stringValue ?? "none")
            entry["sni"] = .string(s["sni"]?.stringValue ?? "")
            entry["flow"] = .string(s["flow"]?.stringValue ?? "")
            let tls = TLSVerification.flags(of: s)
            entry[TLSVerification.pinnedKey] = .bool(tls.pinned)
            entry[TLSVerification.insecureIgnoredKey] = .bool(tls.insecureIgnored)
            entry["isActive"] = .bool(s["id"]?.stringValue == activeId)
            entry["engine"] = .string(UpstreamEngineRegistry.engineForServer(.object(s)).rawValue)
            entry["relayServerId"] = relayIdVal
            entry["relayServerName"] = relayNameVal
            entry["subscriptionId"] = subIdVal
            entry["vlessEncryption"] = .bool(ServerImport.hasVlessEncryption(s))
            entry["orphaned"] = .bool(s["orphaned"]?.boolValue ?? false)
            entry["antiDpi"] = AntiDPI.infoJSON(for: s)
            result.append(.object(entry))
        }
        return result
    }

    // MARK: - Profile validation helper

    public static func validateServerProfile(
        _ profile: [String: JSONValue],
        paths: NukeroPaths = .system,
        runner: CommandRunner = BoundedProcess()
    ) -> (ok: Bool, message: String) {
        if UpstreamEngineRegistry.engineForServer(.object(profile)) == .amneziaWG {
            do {
                let daemonCfg = try ServerImport.validationDaemonConfig(for: profile, paths: paths)
                let (ok, err) = AWGConfig.validateDaemonConfig(daemonCfg, paths: paths, runner: runner)
                return (ok, ok ? "" : "AmneziaWG configuration failed validation: \(err)")
            } catch {
                return (false, "AmneziaWG configuration failed validation: \(error)")
            }
        }
        guard let xrayCfg = profile["xrayConfig"]?.objectValue else {
            return (false, "Generated Xray configuration failed syntax validation: missing xrayConfig")
        }
        let (ok, err) = XrayConfigBuilder.validateConfig(xrayCfg, paths: paths, runner: runner)
        return (ok, ok ? "" : "Generated Xray configuration failed syntax validation: \(err)")
    }

    // MARK: - Import

    public static func importServer(
        rawInput: String,
        sourcePath: String? = nil,
        fromStdin: Bool = true,
        paths: NukeroPaths = .system,
        runner: CommandRunner = BoundedProcess(),
        prober: BypassProbing? = nil
    ) -> CommandOutput {
        let text: String
        var name: String
        do {
            let split = try ServerImport.splitImportRequest(rawInput)
            text = split.text
            name = split.name
        } catch {
            return .error("\(error)")
        }

        if text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
            return .error("Configuration input is empty")
        }
        if name.isEmpty && !fromStdin && ServerImport.detectFormat(text) == ServerImport.formatAWGConf {
            name = ServerImport.nameFromConfigPath(sourcePath ?? "")
        }

        let parsed: ServerImport.ParseResult
        do {
            parsed = try ServerImport.parseServerText(text, name: name, prober: prober)
        } catch {
            return .error("Failed to parse server configuration: \(error)")
        }

        let (valid, valMsg) = validateServerProfile(parsed.profile, paths: paths, runner: runner)
        if !valid {
            return .error(valMsg)
        }

        var activeId = ""
        do {
            try StateLock.withLock(timeout: 15.0, paths: paths) {
                var store = try ServerStore.load(paths: paths)
                var servers = store["servers"]?.arrayValue ?? []
                servers.append(.object(parsed.profile))
                store["servers"] = .array(servers)
                try ServerStore.save(store, paths: paths)
                activeId = store["activeId"]?.stringValue ?? ""
            }
        } catch {
            return .error("Failed to persist server profile: \(error)")
        }

        var payload: [String: JSONValue] = [
            "status": .string("ok"),
            "detectedFormat": .string(parsed.detectedFormat),
            "server": .object(ServerImport.publicServerView(profile: parsed.profile, activeId: activeId)),
        ]
        if let container = parsed.container, !container.isEmpty {
            payload["container"] = .string(container)
            if !parsed.skippedContainers.isEmpty {
                payload["skippedContainers"] = .array(parsed.skippedContainers.map(JSONValue.string))
            }
        }
        if TLSVerification.flags(of: parsed.profile).insecureIgnored {
            payload["warning"] = .string(TLSVerification.insecureIgnoredWarning)
        }
        return .ok(.object(payload))
    }

    // MARK: - Activate

    /// Exit status of `server activate` when the request's `expect` no longer holds (nothing was changed).
    public static let staleActivationExitCode: Int32 = 3

    public struct ActivationRequest: Equatable {
        public let serverId: String
        public let origin: String
        public let expect: ActivationExpectation?
    }

    /// Current values of every field an automatic switch was decided on (same definitions as netwatch).
    public static func currentActivationState(paths: NukeroPaths = .system, store: [String: JSONValue]) -> ActivationExpectation {
        let desiredRaw = (try? String(contentsOfFile: paths.desiredStatePath, encoding: .utf8)) ?? ""
        let paused = PauseStateStore.isPauseInEffect(paths: paths)
        let active = store["activeId"]?.stringValue
        let preferred = RelayEndpointResolver.effectivePreferredId(store: store)
        let enabledRaw = FileManager.default.contents(atPath: paths.failoverSettingsPath)
            .flatMap { try? JSONValue.parse(data: $0) }?.objectValue?["enabled"]
        var enabled = true
        if case .bool(let flag)? = enabledRaw { enabled = flag }
        return ActivationExpectation(
            activeServerId: (active?.isEmpty == false) ? active : nil,
            preferredServerId: preferred.isEmpty ? nil : preferred,
            desiredStateOn: desiredRaw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() == "on",
            captivePauseActive: paused,
            failoverEnabled: enabled,
            settingsGeneration: ActivationExpectation.readSettingsGeneration(path: paths.failoverSettingsPath)
        )
    }

    public static func parseActivationRequest(rawInput: String, fromStdin: Bool) throws -> ActivationRequest {
        let serverId: String
        let origin: String
        var expect: ActivationExpectation?
        if fromStdin {
            let trimmed = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.hasPrefix("{") {
                let parsed: JSONValue
                do {
                    parsed = try JSONValue.parse(string: trimmed)
                } catch {
                    throw ServerCoreError.message("Invalid activation request JSON")
                }
                guard let obj = parsed.objectValue, Set(obj.keys).isSubset(of: ["id", "origin", "expect"]) else {
                    throw ServerCoreError.message("Activation request accepts only 'id', 'origin' and 'expect'")
                }
                guard let rawId = obj["id"]?.stringValue else {
                    throw ServerCoreError.message("Invalid activation request")
                }
                let rawOrigin = obj["origin"]?.stringValue ?? "user"
                guard activationOrigins.contains(rawOrigin) else {
                    throw ServerCoreError.message("Invalid activation request")
                }
                serverId = rawId.trimmingCharacters(in: .whitespacesAndNewlines)
                origin = rawOrigin
                if let rawExpect = obj["expect"] {
                    // Only automatic switches carry an expectation; a manual choice always wins.
                    guard rawOrigin != "user",
                          let data = try? rawExpect.encodeData(),
                          let decoded = try? JSONDecoder().decode(ActivationExpectation.self, from: data) else {
                        throw ServerCoreError.message("Invalid activation request")
                    }
                    expect = decoded
                }
            } else {
                serverId = trimmed
                origin = "user"
            }
        } else {
            serverId = rawInput.trimmingCharacters(in: .whitespacesAndNewlines)
            origin = "user"
        }

        guard !serverId.isEmpty && serverId.count <= 128 else {
            throw ServerCoreError.message("Invalid or empty server ID")
        }
        return ActivationRequest(serverId: serverId, origin: origin, expect: expect)
    }

    public static func recordActivationPreference(
        serverId: String,
        origin: String,
        previousActive: String,
        paths: NukeroPaths = .system
    ) throws {
        var store = try ServerStore.load(paths: paths)
        let ids = Set((store["servers"]?.arrayValue ?? []).compactMap { $0.objectValue?["id"]?.stringValue })
        let current = store["preferredId"]?.stringValue

        let wanted: String
        if origin == "user" {
            wanted = serverId
        } else if let current, ids.contains(current) {
            return
        } else if ids.contains(previousActive) {
            wanted = previousActive
        } else {
            return
        }

        if current != wanted {
            store["preferredId"] = .string(wanted)
            try ServerStore.save(store, paths: paths)
        }
    }

    public static func activateServer(
        rawInput: String,
        fromStdin: Bool,
        paths: NukeroPaths = .system,
        runner: CommandRunner = BoundedProcess(),
        prober: BypassProbing? = nil,
        pollIntervalSec: TimeInterval = 0.5
    ) -> CommandOutput {
        let serverId: String
        let origin: String
        let expect: ActivationExpectation?
        do {
            let request = try parseActivationRequest(rawInput: rawInput, fromStdin: fromStdin)
            (serverId, origin, expect) = (request.serverId, request.origin, request.expect)
        } catch {
            return .error("\(error)")
        }

        var result = ServerActivator.ActivationResult(ok: false, message: "Activation failed")
        var staleField: String?
        do {
            try StateLock.withLock(timeout: 15.0, paths: paths) {
                let store = try ServerStore.load(paths: paths)
                let exists = (store["servers"]?.arrayValue ?? []).contains { $0.objectValue?["id"]?.stringValue == serverId }
                guard exists else {
                    throw ServerCoreError.message("Server ID '\(serverId)' not found in servers.json")
                }
                // An automatic switch decided on older state changes nothing (checked under the state lock).
                if let expect, let field = expect.mismatch(with: currentActivationState(paths: paths, store: store)) {
                    staleField = field
                    return
                }
                let previousActive = store["activeId"]?.stringValue ?? ""
                result = ServerActivator.activate(
                    serverId: serverId,
                    paths: paths,
                    runner: runner,
                    prober: prober,
                    pollIntervalSec: pollIntervalSec
                )
                if result.ok {
                    try recordActivationPreference(serverId: serverId, origin: origin, previousActive: previousActive, paths: paths)
                }
            }
        } catch {
            return .error("\(error)")
        }

        if let staleField {
            return CommandOutput(
                exitCode: staleActivationExitCode,
                payload: .object([
                    "status": .string("stale"),
                    "message": .string("Expected state changed (\(staleField)); nothing was changed"),
                ]),
                isError: true
            )
        }
        if result.ok {
            return .ok(.object([
                "status": .string("ok"),
                "activeId": .string(serverId),
                "origin": .string(origin),
                "message": .string(result.message),
            ]))
        }
        return .error(result.message)
    }

    // MARK: - Delete

    public static func deleteServer(
        rawId: String,
        paths: NukeroPaths = .system
    ) -> CommandOutput {
        let serverId = rawId.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !serverId.isEmpty && serverId.count <= 128 else {
            return .error("Failed deleting server profile: Invalid or empty server ID")
        }

        var outcome: CommandOutput? = nil
        do {
            try StateLock.withLock(timeout: 15.0, paths: paths) {
                var store = try ServerStore.load(paths: paths)
                let activeId = store["activeId"]?.stringValue ?? ""
                if serverId == activeId {
                    outcome = .error("Cannot delete server \(serverId): server is currently active!")
                    return
                }
                let servers = store["servers"]?.arrayValue ?? []
                let dependents: [String] = servers.compactMap { item in
                    guard let obj = item.objectValue, obj["relayServerId"]?.stringValue == serverId else { return nil }
                    return obj["name"]?.stringValue ?? obj["id"]?.stringValue ?? ""
                }
                if !dependents.isEmpty {
                    outcome = .error("Cannot delete server \(serverId): used as entry relay by \(dependents.joined(separator: ", "))")
                    return
                }

                var found = false
                var remaining: [JSONValue] = []
                for item in servers {
                    if item.objectValue?["id"]?.stringValue == serverId {
                        found = true
                    } else {
                        remaining.append(item)
                    }
                }
                if !found {
                    outcome = .error("Server profile with ID '\(serverId)' not found")
                    return
                }

                store["servers"] = .array(remaining)
                if store["preferredId"]?.stringValue == serverId {
                    store.removeValue(forKey: "preferredId")
                }
                try ServerStore.save(store, paths: paths)
            }
        } catch {
            return .error("Failed deleting server profile: \(error)")
        }

        if let outcome { return outcome }
        return .ok(.object([
            "status": .string("ok"),
            "deletedId": .string(serverId),
        ]))
    }

    // MARK: - Sync PF

    public static func syncPF(
        paths: NukeroPaths = .system,
        runner: CommandRunner = BoundedProcess(),
        prober: BypassProbing? = nil
    ) -> CommandOutput {
        let resolvedProber = prober ?? BypassProbeClient(paths: paths, runner: runner)
        var outcome: CommandOutput? = nil

        do {
            try StateLock.withLock(timeout: 15.0, paths: paths) {
                let fm = FileManager.default
                var store: [String: JSONValue]? = try ServerStore.load(paths: paths)

                var activeSrv: [String: JSONValue]? = nil
                var egressId: String? = nil
                var host = ""
                var port = 443
                var prevIPs: [String] = []

                if let st = store {
                    activeSrv = RelayEndpointResolver.findServerById(store: st, serverId: st["activeId"]?.stringValue)
                    if let activeSrv {
                        let egress = RelayEndpointResolver.effectiveEgressServer(store: st, server: activeSrv)
                        egressId = egress["id"]?.stringValue
                        host = (egress["host"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
                        port = egress["port"]?.intValue ?? 443
                        prevIPs = (egress["resolvedIps"]?.arrayValue ?? [])
                            .compactMap { $0.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines) }
                            .filter { !$0.isEmpty }
                    }
                }

                if host.isEmpty && fm.fileExists(atPath: paths.xrayConfPath),
                   let data = try? Data(contentsOf: URL(fileURLWithPath: paths.xrayConfPath)),
                   let parsed = try? JSONValue.parse(data: data).objectValue {
                    let ep = RelayEndpointResolver.extractXrayEndpoint(parsed)
                    host = ep.address
                    port = ep.port
                }

                var ips: [String] = []
                if !host.isEmpty {
                    ips = resolvedProber.resolveIPv4DirectViaGID890(hostname: host)
                }
                if ips.isEmpty { ips = prevIPs }
                if ips.isEmpty {
                    let ep = RelayEndpointResolver.getActiveRelayEndpoint(paths: paths, prober: resolvedProber)
                    ips = ep.ips
                    port = ep.port
                }
                if ips.isEmpty {
                    outcome = .error("No active relay endpoint found")
                    return
                }

                ips = Array(Set(ips)).sorted()

                let portRange = RelayEndpointResolver.getActiveRelayPortRange(paths: paths)
                let egRes = PFEgress.apply(ips: ips, port: String(port), udpPortRange: portRange, file: paths.pfEgressFile, load: true, runner: runner)
                if !egRes.ok {
                    outcome = .error(egRes.message)
                    return
                }

                let ipsChanged = (Set(ips) != Set(prevIPs))
                if var st = store, let egressId, ipsChanged {
                    var servers = st["servers"]?.arrayValue ?? []
                    if let idx = servers.firstIndex(where: { $0.objectValue?["id"]?.stringValue == egressId }),
                       var egressObj = servers[idx].objectValue {
                        egressObj["resolvedIps"] = .array(ips.map(JSONValue.string))
                        servers[idx] = .object(egressObj)
                        st["servers"] = .array(servers)
                        store = st
                        try? ServerStore.save(st, paths: paths)
                    }

                    // Keep utun99 route_exclude_address in sync with rotated relay IP
                    let tmpSB = "\(paths.singboxConfPath).tmp_\(getpid())"
                    defer {
                        if fm.fileExists(atPath: tmpSB) {
                            try? fm.removeItem(atPath: tmpSB)
                        }
                    }
                    let (currentRules, _) = SingBoxBuilder.readRules(paths: paths, createIfMissing: false)
                    if let updatedSB = try? SingBoxBuilder.buildConfig(rules: currentRules, relayIPs: ips, paths: paths),
                       let data = try? updatedSB.encodeData(pretty: true, sortedKeys: false),
                       (try? AtomicFile.write(data, to: tmpSB, mode: 0o600)) != nil {
                        let (valid, _) = SingBoxBuilder.validateConfigFile(configPath: tmpSB, paths: paths, runner: runner)
                        if valid, rename(tmpSB, paths.singboxConfPath) == 0 {
                            _ = chmod(paths.singboxConfPath, 0o600)
                            if DaemonStatusReader.getSingboxProcessStatus(runner: runner).running {
                                LogRotation.rotateDaemonLogIfNeeded(path: paths.logSingboxPath)
                                _ = runner.run(Launchctl.binary, ["kickstart", "-k", "system/com.nukero.singbox"], timeout: 10.0)
                            }
                        }
                    }
                }

                var engineRestarted = false
                if let activeSrv, UpstreamEngineRegistry.engineForServer(.object(activeSrv)) == .amneziaWG {
                    let (awgChanged, awgErr) = ServerActivator.syncAWGDaemonConfig(
                        server: activeSrv,
                        relayIPs: ips,
                        paths: paths,
                        runner: runner
                    )
                    if !awgErr.isEmpty {
                        outcome = .error(awgErr)
                        return
                    }
                    if awgChanged && UpstreamEngineRegistry.getEngineProcessStatus(.amneziaWG, paths: paths, runner: runner).running {
                        LogRotation.rotateDaemonLogIfNeeded(
                            path: paths.logAwgPath,
                            ownerUser: "_nukero_proxy",
                            groupName: "nukero-proxy"
                        )
                        _ = runner.run(
                            Launchctl.binary,
                            ["kickstart", "-k", UpstreamEngineRegistry.engineService(.amneziaWG, paths: paths)],
                            timeout: 10.0
                        )
                        engineRestarted = true
                    }
                }

                outcome = .ok(.object([
                    "status": .string("ok"),
                    "ips": .array(ips.map(JSONValue.string)),
                    "port": .int(Int64(port)),
                    "ipsChanged": .bool(ipsChanged),
                    "engineRestarted": .bool(engineRestarted),
                    "message": .string(egRes.message),
                ]))
            }
        } catch {
            return .error("\(error)")
        }

        return outcome ?? .error("sync-pf failed")
    }

    // MARK: - Ping

    /// Report for the ACTIVE AmneziaWG server while its daemon is RUNNING, from the daemon's own status
    /// file only — never a handshake probe (a second handshake with the same key would move the peer's
    /// endpoint and break the live tunnel). `state`: `up` (fresh handshake), `stale` (no recent handshake)
    /// or `unknown` (status file missing or written by another process).
    /// Returns `nil` when the daemon is not running (VPN off, captive pause, other engine): there is no
    /// live tunnel to disturb, so the caller probes the server like any other one.
    public static func activeAWGPing(
        server: [String: JSONValue],
        paths: NukeroPaths = .system,
        runner: CommandRunner = BoundedProcess(),
        now: TimeInterval = Date().timeIntervalSince1970
    ) -> [String: JSONValue]? {
        let resolved = (server["resolvedIps"]?.arrayValue ?? []).compactMap { $0.stringValue }.filter { !$0.isEmpty }
        func item(state: String, reachable: Bool, rtt: Int?, error: String?) -> [String: JSONValue] {
            [
                "id": .string(server["id"]?.stringValue ?? ""),
                "name": .string(server["name"]?.stringValue ?? "Unnamed"),
                "host": .string(server["host"]?.stringValue ?? ""),
                "ip": resolved.first.map(JSONValue.string) ?? .null,
                "port": .int(Int64(server["port"]?.intValue ?? 443)),
                "latencyMs": (reachable && (rtt ?? 0) > 0) ? .int(Int64(rtt ?? 0)) : .null,
                "reachable": .bool(reachable),
                "state": .string(state),
                "error": error.map(JSONValue.string) ?? .null,
            ]
        }
        let proc = UpstreamEngineRegistry.getEngineProcessStatus(.amneziaWG, paths: paths, runner: runner)
        guard proc.running else { return nil }
        let status = UpstreamEngineRegistry.readAwgStatus(paths: paths)
        guard UpstreamEngineRegistry.awgStatusBelongsTo(status: status, pid: proc.pid) else {
            return item(state: "unknown", reachable: false, rtt: nil,
                        error: "Unknown: no status from the running AmneziaWG daemon")
        }
        let isUp = (status?["up"]?.boolValue == true)
        let age = isUp ? UpstreamEngineRegistry.awgHandshakeAgeSec(status: status, now: now) : nil
        let reachable = (age != nil && (age ?? Int.max) < NukeroConstants.awgHandshakeFreshSec)
        return item(
            state: reachable ? "up" : "stale",
            reachable: reachable,
            rtt: status?["handshakeRttMs"]?.intValue,
            error: reachable ? nil : "No recent AmneziaWG handshake"
        )
    }

    public static func pingServers(
        servers: [[String: JSONValue]],
        activeId: String,
        targetIDs: Set<String>? = nil,
        paths: NukeroPaths = .system,
        runner: CommandRunner = BoundedProcess(),
        prober: BypassProbing? = nil,
        now: TimeInterval = Date().timeIntervalSince1970,
        settings: PingSettings? = nil
    ) -> [JSONValue] {
        let resolvedProber = prober ?? BypassProbeClient(paths: paths, runner: runner)
        let storeView: [String: JSONValue] = ["servers": .array(servers.map(JSONValue.object))]
        // Keep the entire catalog available for relay and active-engine resolution.
        let targets = targetIDs.map { ids in servers.filter { ids.contains($0["id"]?.stringValue ?? "") } } ?? servers
        var byId: [String: [String: JSONValue]] = [:]
        var toProbe: [[String: JSONValue]] = []

        // Check once if the live Xray daemon is running so the active Xray server can be
        // URL-tested directly through 127.0.0.1:18089 without spawning a duplicate Xray instance.
        let activeXrayRunning: Bool = {
            guard !activeId.isEmpty, targetIDs?.contains(activeId) != false,
                  let activeSrv = servers.first(where: { $0["id"]?.stringValue == activeId }),
                  UpstreamEngineRegistry.engineForServer(.object(activeSrv)) != .amneziaWG else {
                return false
            }
            let out = runner.run("/bin/launchctl", ["print", "system/com.nukero.xray"], timeout: 2.0)
            return out.succeeded && out.stdout.contains("state = running")
        }()

        for server in targets {
            let sid = server["id"]?.stringValue ?? ""
            if UpstreamEngineRegistry.engineForServer(.object(server)) != .amneziaWG {
                let local = sid == activeId && activeXrayRunning
                let entry = xrayProbeEntry(server: server, storeView: storeView, useLocalProxy: local)
                if let relayID = server["relayServerId"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
                   !relayID.isEmpty {
                    let relay = RelayEndpointResolver.effectiveEgressServer(store: storeView, server: server)
                    guard relayID != sid, relay["id"]?.stringValue == relayID,
                          (relay["relayServerId"]?.stringValue ?? "").isEmpty,
                          let host = relay["host"]?.stringValue, !host.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
                          let port = relay["port"]?.intValue, (1...65535).contains(port),
                          local || entry["xrayProbeOutbounds"]?.arrayValue?.count == 2 else {
                        // Never fall back to probing a chain's exit directly.
                        byId[sid] = [
                            "id": .string(sid), "name": server["name"] ?? .string("Unnamed"),
                            "host": .string(""), "ip": .null, "port": .int(0), "latencyMs": .null,
                            "reachable": .bool(false), "error": .string("Unavailable entry relay"),
                        ]
                        continue
                    }
                }
                toProbe.append(entry)
                continue
            }
            if sid == activeId, let live = activeAWGPing(server: server, paths: paths, runner: runner, now: now) {
                // Invariant: while the AWG daemon runs, its server never reaches the handshake probe,
                // whatever the status file says. Without a running daemon it is probed like any server.
                byId[sid] = live
                continue
            }
            var probeServer = server
            if let daemonCfg = try? ServerImport.validationDaemonConfig(for: server, paths: paths) {
                probeServer["awgProbeConfig"] = .object(daemonCfg)
            } else {
                probeServer["awgProbeConfig"] = .null
            }
            toProbe.append(probeServer)
        }

        if !toProbe.isEmpty {
            let results = resolvedProber.pingServersViaGID890(servers: toProbe, timeout: 2.0, settings: settings)
            for item in results {
                if let obj = item.toJSONValue().objectValue {
                    byId[item.id] = obj
                }
            }
        }

        var ordered: [JSONValue] = []
        for server in targets {
            let sid = server["id"]?.stringValue ?? ""
            if var item = byId[sid] {
                item["engine"] = .string(UpstreamEngineRegistry.engineForServer(.object(server)).rawValue)
                ordered.append(.object(item))
            }
        }
        return ordered
    }

    /// One `pingServersViaGID890` item for an Xray server: dialed at its effective egress (the
    /// entry relay of a chain, PF `nukero/egress`), URL-tested either through the live daemon
    /// (`useLocalProxy`) or by an ephemeral Xray running the server's runtime outbounds.
    static func xrayProbeEntry(
        server: [String: JSONValue],
        storeView: [String: JSONValue],
        useLocalProxy: Bool
    ) -> [String: JSONValue] {
        let egress = RelayEndpointResolver.effectiveEgressServer(store: storeView, server: server)
        var probeServer = server
        if egress["id"]?.stringValue != server["id"]?.stringValue {
            probeServer["host"] = egress["host"] ?? server["host"] ?? .string("")
            probeServer["port"] = egress["port"] ?? server["port"] ?? .int(443)
            probeServer["resolvedIps"] = egress["resolvedIps"] ?? .array([])
        }
        if useLocalProxy {
            probeServer["useLocalProxyPort"] = .int(Int64(NukeroConstants.httpProxyPort))
        } else {
            let probeOuts = XrayConfigBuilder.extractProbeOutbounds(server: server, egressServer: egress)
            if !probeOuts.isEmpty {
                probeServer["xrayProbeOutbounds"] = .array(probeOuts.map(JSONValue.object))
            }
        }
        return probeServer
    }

    // MARK: - Export (root-only, intentionally NOT in sudoers)

    /// Implements `nukero server export --stdin` (`{"id": "..."}`).
    /// Returns `{status, id, name, format, payload}` where format is `uri`, `awg-conf`, or `xray-json`.
    public static func exportServer(
        rawInput: String,
        paths: NukeroPaths = .system
    ) -> CommandOutput {
        guard let req = try? JSONValue.parse(string: rawInput),
              let targetId = req["id"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
              !targetId.isEmpty else {
            return .error("Expected JSON object with 'id' field")
        }
        guard let store = try? ServerStore.load(paths: paths) else { return .error(ServerStore.readFailure) }
        guard let server = RelayEndpointResolver.findServerById(store: store, serverId: targetId) else {
            return .error("Server '\(targetId)' not found")
        }
        let name = server["name"]?.stringValue ?? "Nukero"

        if let rawUri = server["rawUri"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines),
           !rawUri.isEmpty {
            return .ok(.object([
                "status": .string("ok"),
                "id": .string(targetId),
                "name": .string(name),
                "format": .string("uri"),
                "payload": .string(rawUri),
            ]))
        }

        if let awgCfg = server["awgConfig"]?.objectValue {
            do {
                let conf = try AWGConfig.renderConf(awgCfg)
                return .ok(.object([
                    "status": .string("ok"),
                    "id": .string(targetId),
                    "name": .string(name),
                    "format": .string("awg-conf"),
                    "payload": .string(conf),
                ]))
            } catch {
                return .error("\(error)")
            }
        }

        if let xrayCfg = server["xrayConfig"]?.objectValue,
           let outbounds = xrayCfg["outbounds"]?.arrayValue {
            let skipProtos: Set<String> = ["freedom", "direct", "blackhole"]
            if let proxyOut = outbounds.compactMap(\.objectValue).first(where: {
                !skipProtos.contains(($0["protocol"]?.stringValue ?? "").lowercased())
            }) {
                let exportObj: JSONValue = .object([
                    "remarks": .string(name),
                    "outbounds": .array([.object(proxyOut)]),
                ])
                if let data = try? exportObj.encodeData(pretty: true, sortedKeys: true) {
                    return .ok(.object([
                        "status": .string("ok"),
                        "id": .string(targetId),
                        "name": .string(name),
                        "format": .string("xray-json"),
                        "payload": .string(String(decoding: data, as: UTF8.self)),
                    ]))
                }
            }
        }

        return .error("Server '\(name)' has no exportable configuration")
    }

    // MARK: - Root-only internal helpers for install.sh

    /// Implements `nukero internal sync-awg` (replaces `install.sh` Python block).
    public static func internalSyncAWG(
        paths: NukeroPaths = .system,
        runner: CommandRunner = BoundedProcess(),
        prober: BypassProbing? = nil
    ) -> (ok: Bool, status: String) {
        guard let store = try? ServerStore.load(paths: paths) else { return (false, ServerStore.readFailure) }
        let activeId = store["activeId"]?.stringValue ?? ""
        let server = RelayEndpointResolver.findServerById(store: store, serverId: activeId) ?? [:]
        let (ips, _) = RelayEndpointResolver.getActiveRelayEndpoint(paths: paths, prober: prober)
        let (changed, err) = ServerActivator.syncAWGDaemonConfig(
            server: server,
            relayIPs: ips,
            paths: paths,
            runner: runner
        )
        if !err.isEmpty {
            return (false, err)
        }
        return (true, changed ? "updated" : "unchanged")
    }
}
