import BypassProbeCore
import CoreRuntime
import Darwin
import Foundation
import RoutingCore
import StateCore
import SysNetCore
import NukeroSchema

/// Profile edits, including relay changes and Anti-DPI preflight checks.
extension ServerCommands {
    private static func isRenameRequest(_ obj: [String: JSONValue]) -> Bool {
        Set(obj.keys) == ["id", "name"]
            && obj["id"]?.stringValue != nil
            && obj["name"]?.stringValue != nil
    }

    private static func isReplaceRequest(_ obj: [String: JSONValue]) -> Bool {
        let keys = Set(obj.keys)
        return keys.isSubset(of: ["id", "config", "name"])
            && obj["id"]?.stringValue != nil
            && obj["config"]?.stringValue != nil
    }

    private static func isSetRelayRequest(_ obj: [String: JSONValue]) -> Bool {
        guard Set(obj.keys) == ["id", "relayServerId"], obj["id"]?.stringValue != nil else { return false }
        if let relayVal = obj["relayServerId"] {
            return relayVal == .null || relayVal.stringValue != nil
        }
        return false
    }

    private static func isSetAntiDpiRequest(_ obj: [String: JSONValue]) -> Bool {
        let keys = Set(obj.keys)
        guard keys == ["id", "antiDpi"] || keys == ["id", "antiDpi", "force"] else { return false }
        if let force = obj["force"], force.boolValue == nil { return false }
        return obj["id"]?.stringValue != nil && obj["antiDpi"]?.objectValue != nil
    }

    /// Everything the anti-DPI preflight measured: the server's own config, its relay link and
    /// the relay's config. The change is applied only if this is unchanged under `StateLock`.
    private static func antiDpiFingerprint(serverId: String, servers: [JSONValue]) -> JSONValue {
        let byId = Dictionary(
            servers.compactMap { $0.objectValue }.compactMap { s in s["id"]?.stringValue.map { ($0, s) } },
            uniquingKeysWith: { a, _ in a }
        )
        let server = byId[serverId]
        let relayId = server?["relayServerId"]?.stringValue
        return .array([
            server?["xrayConfig"] ?? .null,
            relayId.map(JSONValue.string) ?? .null,
            relayId.flatMap { byId[$0]?["xrayConfig"] } ?? .null,
        ])
    }

    enum AntiDPIPreflightVerdict: Equatable {
        /// The server answered through the new masks: apply.
        case passed
        /// Through the current profile it answers, with the new masks it does not: the server
        /// (or its path) drops them. Never applied, so a live tunnel is not swapped for a dead one.
        case rejected(String)
        /// Neither profile got through (offline, server down, probe unavailable): nothing proves
        /// the masks are harmful or harmless. Applied only on an explicit `force`.
        case unverified(String)
    }

    /// Pure decision from the two URL-tests (candidate = new masks, baseline = current profile).
    static func antiDPIPreflightVerdict(candidate: ProbeServerResult?, baseline: ProbeServerResult?) -> AntiDPIPreflightVerdict {
        if candidate?.reachable == true { return .passed }
        let candidateErr = candidate?.error ?? "no probe result"
        if baseline?.reachable == true {
            return .rejected("The server does not answer with these anti-DPI settings (it answers without them): \(candidateErr)")
        }
        return .unverified("Connectivity could not be checked: the server does not answer through the current profile either (\(baseline?.error ?? "no probe result"))")
    }

    /// URL-tests the candidate profile against the current one through ephemeral Xray instances on
    /// the physical interface (GID 890 worker, the same path as `server ping`), OUTSIDE `StateLock`,
    /// in the exact form the daemon would run it (standalone or chained behind its relay).
    private static func antiDpiPreflight(
        serverId: String,
        candidateConfig: [String: JSONValue],
        servers: [JSONValue],
        paths: NukeroPaths,
        runner: CommandRunner,
        prober: BypassProbing?
    ) -> AntiDPIPreflightVerdict {
        guard let baseline = servers.compactMap({ $0.objectValue }).first(where: { $0["id"]?.stringValue == serverId }) else {
            return .unverified("Server profile not found")
        }
        var candidate = baseline
        candidate["xrayConfig"] = .object(candidateConfig)
        let storeView: [String: JSONValue] = ["servers": .array(servers)]
        var baseEntry = xrayProbeEntry(server: baseline, storeView: storeView, useLocalProxy: false)
        var candEntry = xrayProbeEntry(server: candidate, storeView: storeView, useLocalProxy: false)
        guard baseEntry["xrayProbeOutbounds"] != nil, candEntry["xrayProbeOutbounds"] != nil else {
            return .unverified("This profile cannot be URL-tested")
        }
        let baseId = "\(serverId)#antidpi-baseline"
        let candId = "\(serverId)#antidpi-candidate"
        baseEntry["id"] = .string(baseId)
        candEntry["id"] = .string(candId)
        let resolvedProber = prober ?? BypassProbeClient(paths: paths, runner: runner)
        let results = resolvedProber.pingServersViaGID890(servers: [candEntry, baseEntry], timeout: 2.0)
        return antiDPIPreflightVerdict(
            candidate: results.first(where: { $0.id == candId }),
            baseline: results.first(where: { $0.id == baseId })
        )
    }

    /// `{"id", "antiDpi": {"tlsFragment": {...}|null, "udpNoise": {...}|null}}`: sets the server's
    /// finalmask (ADR 0008), validates the exact config(s) Xray will run, reconnects when the server
    /// is live (as the active server or as its entry relay) and rolls back on failure.
    private static func setAntiDpi(
        _ request: [String: JSONValue],
        paths: NukeroPaths,
        runner: CommandRunner,
        prober: BypassProbing?,
        pollIntervalSec: TimeInterval
    ) -> CommandOutput {
        let serverId = (request["id"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !serverId.isEmpty && serverId.count <= 128, let rawOverride = request["antiDpi"] else {
            return .error("Invalid or empty server ID")
        }
        let force = request["force"]?.boolValue == true

        // Connectivity preflight (outside StateLock: a URL-test can take seconds). `xray run -test`
        // only proves the schema; a server or censor can still silently drop e.g. a fragmented
        // REALITY ClientHello, which would leave a fail-closed tunnel with no traffic. Turning masks
        // OFF is never gated, so the way back is always open.
        var preflightFingerprint: JSONValue? = nil
        do {
            guard let snapshot = try? ServerStore.load(paths: paths) else { return .error(ServerStore.readFailure) }
            let servers = snapshot["servers"]?.arrayValue ?? []
            if let current = servers.compactMap({ $0.objectValue }).first(where: { $0["id"]?.stringValue == serverId }) {
                var candidateCfg = current["xrayConfig"]?.objectValue ?? [:]
                let update: [String: JSONValue]
                do {
                    update = try AntiDPI.validatedOverride(rawOverride, for: current)
                    try AntiDPI.apply(update, to: &candidateCfg)
                } catch {
                    return .error("\(error)")
                }
                let addsMask = update.values.contains { $0 != .null }
                if addsMask && !force && current["xrayConfig"]?.objectValue != candidateCfg {
                    switch antiDpiPreflight(
                        serverId: serverId,
                        candidateConfig: candidateCfg,
                        servers: servers,
                        paths: paths,
                        runner: runner,
                        prober: prober
                    ) {
                    case .passed:
                        preflightFingerprint = antiDpiFingerprint(serverId: serverId, servers: servers)
                    case .rejected(let reason):
                        return .error(reason)
                    case .unverified(let reason):
                        return .ok(.object([
                            "status": .string("unverified"),
                            "serverId": .string(serverId),
                            "reason": .string(reason),
                            "activated": .bool(false),
                        ]))
                    }
                }
            }
        }

        var errOutcome: CommandOutput? = nil
        var activated = false
        var info: JSONValue = .null
        do {
            try StateLock.withLock(timeout: 15.0, paths: paths) {
                var store = try ServerStore.load(paths: paths)
                var servers = store["servers"]?.arrayValue ?? []
                guard let idx = servers.firstIndex(where: { $0.objectValue?["id"]?.stringValue == serverId }),
                      let previous = servers[idx].objectValue else {
                    errOutcome = .error("Server profile with ID '\(serverId)' not found")
                    return
                }
                if let preflightFingerprint,
                   antiDpiFingerprint(serverId: serverId, servers: servers) != preflightFingerprint {
                    errOutcome = .error("The server profile changed while its connection was being checked; try again")
                    return
                }
                let update: [String: JSONValue]
                var newCfg = previous["xrayConfig"]?.objectValue ?? [:]
                do {
                    update = try AntiDPI.validatedOverride(rawOverride, for: previous)
                    try AntiDPI.apply(update, to: &newCfg)
                } catch {
                    errOutcome = .error("\(error)")
                    return
                }
                var updated = previous
                updated["xrayConfig"] = .object(newCfg)
                updated[AntiDPI.overrideKey] = .object(AntiDPI.mergedOverride(stored: previous[AntiDPI.overrideKey], update: update))

                // Validate every config Xray could run with this profile: standalone, behind its
                // relay, and as the relay of each dependent exit.
                var toValidate: [[String: JSONValue]] = [newCfg]
                let byId: [String: [String: JSONValue]] = Dictionary(
                    servers.compactMap { $0.objectValue }.compactMap { s in s["id"]?.stringValue.map { ($0, s) } },
                    uniquingKeysWith: { a, _ in a }
                )
                do {
                    if let rid = previous["relayServerId"]?.stringValue, let relayCfg = byId[rid]?["xrayConfig"]?.objectValue {
                        toValidate.append(try XrayConfigBuilder.buildChainedConfig(exitConfig: newCfg, relayConfig: relayCfg))
                    }
                    for dep in byId.values where dep["relayServerId"]?.stringValue == serverId {
                        if let exitCfg = dep["xrayConfig"]?.objectValue {
                            toValidate.append(try XrayConfigBuilder.buildChainedConfig(exitConfig: exitCfg, relayConfig: newCfg))
                        }
                    }
                } catch {
                    errOutcome = .error("Failed building chained Xray configuration: \(error)")
                    return
                }
                for cfg in toValidate {
                    let (ok, err) = XrayConfigBuilder.validateConfig(cfg, paths: paths, runner: runner)
                    if !ok {
                        errOutcome = .error("Xray rejected the anti-DPI settings: \(err)")
                        return
                    }
                }

                servers[idx] = .object(updated)
                store["servers"] = .array(servers)
                try ServerStore.save(store, paths: paths)
                info = AntiDPI.infoJSON(for: updated)

                let activeId = store["activeId"]?.stringValue ?? ""
                let activeUsesIt = activeId == serverId
                    || (byId[activeId]?["relayServerId"]?.stringValue == serverId)
                guard activeUsesIt else { return }
                let act = ServerActivator.activate(
                    serverId: activeId,
                    paths: paths,
                    runner: runner,
                    prober: prober,
                    pollIntervalSec: pollIntervalSec
                )
                if !act.ok {
                    var rollbackStore = try ServerStore.load(paths: paths)
                    var rbServers = rollbackStore["servers"]?.arrayValue ?? []
                    if let rIdx = rbServers.firstIndex(where: { $0.objectValue?["id"]?.stringValue == serverId }) {
                        rbServers[rIdx] = .object(previous)
                        rollbackStore["servers"] = .array(rbServers)
                        try? ServerStore.save(rollbackStore, paths: paths)
                        _ = ServerActivator.activate(
                            serverId: activeId,
                            paths: paths,
                            runner: runner,
                            prober: prober,
                            pollIntervalSec: pollIntervalSec
                        )
                    }
                    errOutcome = .error(act.message)
                    return
                }
                activated = true
            }
        } catch {
            return .error("Failed updating anti-DPI settings: \(error)")
        }
        if let errOutcome { return errOutcome }
        return .ok(.object([
            "status": .string("ok"),
            "serverId": .string(serverId),
            "antiDpi": info,
            "activated": .bool(activated),
        ]))
    }

    private static func renameServer(
        _ request: [String: JSONValue],
        paths: NukeroPaths
    ) -> CommandOutput {
        let serverId = (request["id"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !serverId.isEmpty && serverId.count <= 128 else {
            return .error("Invalid or empty server ID")
        }
        let name: String
        do {
            name = try ServerImport.normalizeServerName(request["name"]?.stringValue ?? "")
        } catch {
            return .error("\(error)")
        }

        var notFound = false
        do {
            try StateLock.withLock(timeout: 15.0, paths: paths) {
                var store = try ServerStore.load(paths: paths)
                var servers = store["servers"]?.arrayValue ?? []
                guard let idx = servers.firstIndex(where: { $0.objectValue?["id"]?.stringValue == serverId }),
                      var srv = servers[idx].objectValue else {
                    notFound = true
                    return
                }
                srv["name"] = .string(name)
                servers[idx] = .object(srv)
                store["servers"] = .array(servers)
                try ServerStore.save(store, paths: paths)
            }
        } catch {
            return .error("Failed renaming server: \(error)")
        }
        if notFound {
            return .error("Server profile with ID '\(serverId)' not found")
        }
        return .ok(.object([
            "status": .string("ok"),
            "serverId": .string(serverId),
            "name": .string(name),
        ]))
    }

    private static func replaceServer(
        _ request: [String: JSONValue],
        paths: NukeroPaths,
        runner: CommandRunner,
        prober: BypassProbing?,
        pollIntervalSec: TimeInterval
    ) -> CommandOutput {
        let serverId = (request["id"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !serverId.isEmpty && serverId.count <= 128 else {
            return .error("Invalid or empty server ID")
        }
        let configText = request["config"]?.stringValue ?? ""
        let parsed: ServerImport.ParseResult
        do {
            parsed = try ServerImport.parseServerText(configText, prober: prober)
        } catch {
            return .error("Failed to parse server configuration: \(error)")
        }

        let (valid, valMsg) = validateServerProfile(parsed.profile, paths: paths, runner: runner)
        if !valid {
            return .error(valMsg)
        }

        var requestedName: String? = nil
        if let rawName = request["name"], rawName != .null {
            guard let nameStr = rawName.stringValue else {
                return .error("Server name must be a string")
            }
            do {
                requestedName = try ServerImport.normalizeServerName(nameStr)
            } catch {
                return .error("\(error)")
            }
        }

        var activated = false
        var msg = ""
        var errOutcome: CommandOutput? = nil

        do {
            try StateLock.withLock(timeout: 15.0, paths: paths) {
                var store = try ServerStore.load(paths: paths)
                var servers = store["servers"]?.arrayValue ?? []
                guard let idx = servers.firstIndex(where: { $0.objectValue?["id"]?.stringValue == serverId }),
                      let previous = servers[idx].objectValue else {
                    errOutcome = .error("Server profile with ID '\(serverId)' not found")
                    return
                }

                let dependents: [[String: JSONValue]] = servers.compactMap { item in
                    guard let obj = item.objectValue, obj["relayServerId"]?.stringValue == serverId else { return nil }
                    return obj
                }
                if !dependents.isEmpty && UpstreamEngineRegistry.engineForServer(.object(parsed.profile)) != .xray {
                    let depNames = dependents.map { $0["name"]?.stringValue ?? $0["id"]?.stringValue ?? "" }.joined(separator: ", ")
                    errOutcome = .error("Cannot replace server with AmneziaWG: it is used as entry relay by \(depNames)")
                    return
                }

                let finalName = requestedName
                    ?? previous["name"]?.stringValue
                    ?? parsed.profile["name"]?.stringValue
                    ?? "Unnamed"
                var replacement = parsed.profile
                replacement["id"] = .string(serverId)
                replacement["name"] = .string(finalName)

                if let prevRelayRaw = previous["relayServerId"]?.stringValue {
                    let prevRelayId = prevRelayRaw.trimmingCharacters(in: .whitespacesAndNewlines)
                    if !prevRelayId.isEmpty && UpstreamEngineRegistry.engineForServer(.object(replacement)) == .xray,
                       let relaySrv = RelayEndpointResolver.findServerById(store: store, serverId: prevRelayId),
                       UpstreamEngineRegistry.engineForServer(.object(relaySrv)) == .xray,
                       let exitCfg = replacement["xrayConfig"]?.objectValue,
                       let relayCfg = relaySrv["xrayConfig"]?.objectValue {
                        let chained = try XrayConfigBuilder.buildChainedConfig(exitConfig: exitCfg, relayConfig: relayCfg)
                        let (okChain, errChain) = XrayConfigBuilder.validateConfig(chained, paths: paths, runner: runner)
                        if !okChain {
                            errOutcome = .error("Chained Xray configuration failed validation: \(errChain)")
                            return
                        }
                        replacement["relayServerId"] = .string(prevRelayId)
                    }
                }

                servers[idx] = .object(replacement)
                store["servers"] = .array(servers)
                try ServerStore.save(store, paths: paths)

                msg = "Server '\(finalName)' updated"
                let activeId = store["activeId"]?.stringValue ?? ""
                let activeSrv = RelayEndpointResolver.findServerById(store: store, serverId: activeId)
                let needsReactivate = (activeId == serverId) || (activeSrv?["relayServerId"]?.stringValue == serverId)
                if needsReactivate && !activeId.isEmpty {
                    let act = ServerActivator.activate(
                        serverId: activeId,
                        paths: paths,
                        runner: runner,
                        prober: prober,
                        pollIntervalSec: pollIntervalSec
                    )
                    if !act.ok {
                        var rollbackStore = try ServerStore.load(paths: paths)
                        var rbServers = rollbackStore["servers"]?.arrayValue ?? []
                        for i in rbServers.indices where rbServers[i].objectValue?["id"]?.stringValue == serverId {
                            rbServers[i] = .object(previous)
                        }
                        rollbackStore["servers"] = .array(rbServers)
                        try? ServerStore.save(rollbackStore, paths: paths)
                        errOutcome = .error(act.message)
                        return
                    }
                    msg = act.message
                    activated = true
                }
            }
        } catch {
            return .error("Failed saving/activating server profile: \(error)")
        }

        if let errOutcome { return errOutcome }

        let resolved = (parsed.profile["resolvedIps"]?.arrayValue ?? []).compactMap { $0.stringValue }.filter { !$0.isEmpty }
        let relayIP = resolved.first ?? (parsed.profile["host"]?.stringValue ?? "")
        let relayPort = parsed.profile["port"]?.intValue ?? 443
        return .ok(.object([
            "status": .string("ok"),
            "serverId": .string(serverId),
            "detectedFormat": .string(parsed.detectedFormat),
            "activated": .bool(activated),
            "relayIp": .string(relayIP),
            "relayPort": .int(Int64(relayPort)),
            "message": .string(msg),
        ]))
    }

    private static func setRelay(
        _ request: [String: JSONValue],
        paths: NukeroPaths,
        runner: CommandRunner,
        prober: BypassProbing?,
        pollIntervalSec: TimeInterval
    ) -> CommandOutput {
        let serverId = (request["id"]?.stringValue ?? "").trimmingCharacters(in: .whitespacesAndNewlines)
        guard !serverId.isEmpty && serverId.count <= 128 else {
            return .error("Invalid or empty server ID")
        }
        let rawRelay = request["relayServerId"]?.stringValue?.trimmingCharacters(in: .whitespacesAndNewlines)
        let relayId: String? = (rawRelay?.isEmpty == false) ? rawRelay : nil
        if let relayId, relayId.count > 128 {
            return .error("Invalid relay server ID")
        }
        if relayId == serverId {
            return .error("Server profile cannot chain through itself")
        }

        var relayName: String? = nil
        var activated = false
        var msg = ""
        var errOutcome: CommandOutput? = nil

        do {
            try StateLock.withLock(timeout: 15.0, paths: paths) {
                var store = try ServerStore.load(paths: paths)
                var servers = store["servers"]?.arrayValue ?? []
                guard let idx = servers.firstIndex(where: { $0.objectValue?["id"]?.stringValue == serverId }),
                      var server = servers[idx].objectValue else {
                    errOutcome = .error("Server profile with ID '\(serverId)' not found")
                    return
                }
                if UpstreamEngineRegistry.engineForServer(.object(server)) != .xray {
                    errOutcome = .error("Chained relay is only supported for Xray server profiles")
                    return
                }

                if let relayId {
                    let dependents: [String] = servers.compactMap { item in
                        guard let obj = item.objectValue, obj["relayServerId"]?.stringValue == serverId else { return nil }
                        return obj["name"]?.stringValue ?? obj["id"]?.stringValue ?? ""
                    }
                    if !dependents.isEmpty {
                        errOutcome = .error("Cannot chain this server: it is already used as entry relay by \(dependents.joined(separator: ", "))")
                        return
                    }
                    guard let relaySrv = RelayEndpointResolver.findServerById(store: store, serverId: relayId) else {
                        errOutcome = .error("Relay server with ID '\(relayId)' not found")
                        return
                    }
                    if UpstreamEngineRegistry.engineForServer(.object(relaySrv)) != .xray {
                        errOutcome = .error("Entry relay must be an Xray server profile")
                        return
                    }
                    if let nested = relaySrv["relayServerId"]?.stringValue, !nested.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                        errOutcome = .error("Multi-hop relay chains are not supported")
                        return
                    }
                    guard let baseCfg = server["xrayConfig"]?.objectValue,
                          let relayCfg = relaySrv["xrayConfig"]?.objectValue else {
                        errOutcome = .error("Both exit and relay profiles must contain valid xrayConfig")
                        return
                    }
                    let chainedCfg: [String: JSONValue]
                    do {
                        chainedCfg = try XrayConfigBuilder.buildChainedConfig(exitConfig: baseCfg, relayConfig: relayCfg)
                    } catch {
                        errOutcome = .error("Failed building chained Xray configuration: \(error)")
                        return
                    }
                    let (okVal, errVal) = XrayConfigBuilder.validateConfig(chainedCfg, paths: paths, runner: runner)
                    if !okVal {
                        errOutcome = .error("Chained Xray configuration failed validation: \(errVal)")
                        return
                    }
                    relayName = relaySrv["name"]?.stringValue
                }

                let prevRelayId = server["relayServerId"]
                if let relayId {
                    server["relayServerId"] = .string(relayId)
                } else {
                    server.removeValue(forKey: "relayServerId")
                }
                servers[idx] = .object(server)
                store["servers"] = .array(servers)
                try ServerStore.save(store, paths: paths)

                let srvName = server["name"]?.stringValue ?? "Unnamed"
                msg = (relayId != nil)
                    ? "Relay '\(relayName ?? "")' attached to '\(srvName)'"
                    : "Relay cleared on '\(srvName)'"

                if store["activeId"]?.stringValue == serverId {
                    let act = ServerActivator.activate(
                        serverId: serverId,
                        paths: paths,
                        runner: runner,
                        prober: prober,
                        pollIntervalSec: pollIntervalSec
                    )
                    if !act.ok {
                        var rollbackStore = try ServerStore.load(paths: paths)
                        var rbServers = rollbackStore["servers"]?.arrayValue ?? []
                        if let rIdx = rbServers.firstIndex(where: { $0.objectValue?["id"]?.stringValue == serverId }),
                           var restored = rbServers[rIdx].objectValue {
                            if let prevRelayId {
                                restored["relayServerId"] = prevRelayId
                            } else {
                                restored.removeValue(forKey: "relayServerId")
                            }
                            rbServers[rIdx] = .object(restored)
                            rollbackStore["servers"] = .array(rbServers)
                            try? ServerStore.save(rollbackStore, paths: paths)
                        }
                        errOutcome = .error(act.message)
                        return
                    }
                    msg = act.message
                    activated = true
                }
            }
        } catch {
            return .error("Failed updating server relay: \(error)")
        }

        if let errOutcome { return errOutcome }
        return .ok(.object([
            "status": .string("ok"),
            "serverId": .string(serverId),
            "relayServerId": relayId.map(JSONValue.string) ?? .null,
            "relayServerName": relayName.map(JSONValue.string) ?? .null,
            "activated": .bool(activated),
            "message": .string(msg),
        ]))
    }

    public static func updateServer(
        rawJSON: String,
        paths: NukeroPaths = .system,
        runner: CommandRunner = BoundedProcess(),
        prober: BypassProbing? = nil,
        pollIntervalSec: TimeInterval = 0.5
    ) -> CommandOutput {
        let parsed: JSONValue
        do {
            parsed = try JSONValue.parse(string: rawJSON)
        } catch {
            return .error("Failed to parse Xray JSON config: \(error)")
        }
        guard let obj = parsed.objectValue else {
            return .error("Failed to parse Xray JSON config: expected JSON object")
        }

        if isRenameRequest(obj) {
            return renameServer(obj, paths: paths)
        }
        if isReplaceRequest(obj) {
            return replaceServer(obj, paths: paths, runner: runner, prober: prober, pollIntervalSec: pollIntervalSec)
        }
        if isSetRelayRequest(obj) {
            return setRelay(obj, paths: paths, runner: runner, prober: prober, pollIntervalSec: pollIntervalSec)
        }
        if isSetAntiDpiRequest(obj) {
            return setAntiDpi(obj, paths: paths, runner: runner, prober: prober, pollIntervalSec: pollIntervalSec)
        }

        let profile: [String: JSONValue]
        do {
            profile = try ServerProfileBuilder.parseXrayServerJSON(obj, defaultName: "Custom JSON Server", prober: prober)
        } catch {
            return .error("\(error)")
        }

        guard let xrayCfg = profile["xrayConfig"]?.objectValue else {
            return .error("Xray syntax validation failed: missing xrayConfig")
        }
        let (okVal, errVal) = XrayConfigBuilder.validateConfig(xrayCfg, paths: paths, runner: runner)
        if !okVal {
            return .error("Xray syntax validation failed: \(errVal)")
        }

        var targetId = ""
        var actResult = ServerActivator.ActivationResult(ok: false, message: "Activation failed")
        do {
            try StateLock.withLock(timeout: 15.0, paths: paths) {
                var store = try ServerStore.load(paths: paths)
                var servers = store["servers"]?.arrayValue ?? []
                if let idx = servers.firstIndex(where: { item in
                    guard let s = item.objectValue else { return false }
                    return s["host"] == profile["host"]
                        && s["port"] == profile["port"]
                        && s["name"] == profile["name"]
                }), var existing = servers[idx].objectValue {
                    let existingId = existing["id"]?.stringValue ?? ""
                    for (k, v) in profile where k != "id" {
                        existing[k] = v
                    }
                    // A user-supplied config makes this the user's own profile: no longer an orphan.
                    existing.removeValue(forKey: "orphaned")
                    existing.removeValue(forKey: SubscriptionCommands.orphanedFromKey)
                    servers[idx] = .object(existing)
                    targetId = existingId
                } else {
                    servers.append(.object(profile))
                    targetId = profile["id"]?.stringValue ?? ""
                }
                store["servers"] = .array(servers)
                try ServerStore.save(store, paths: paths)
                actResult = ServerActivator.activate(
                    serverId: targetId,
                    paths: paths,
                    runner: runner,
                    prober: prober,
                    pollIntervalSec: pollIntervalSec
                )
            }
        } catch {
            return .error("Failed saving/activating server profile: \(error)")
        }

        if !actResult.ok {
            return .error(actResult.message)
        }
        let resolved = (profile["resolvedIps"]?.arrayValue ?? []).compactMap { $0.stringValue }.filter { !$0.isEmpty }
        let relayIP = resolved.first ?? (profile["host"]?.stringValue ?? "")
        let relayPort = profile["port"]?.intValue ?? 443
        return .ok(.object([
            "status": .string("ok"),
            "serverId": .string(targetId),
            "relayIp": .string(relayIP),
            "relayPort": .int(Int64(relayPort)),
            "message": .string(actResult.message),
        ]))
    }
}
