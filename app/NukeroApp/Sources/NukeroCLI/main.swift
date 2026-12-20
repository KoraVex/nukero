import CoreRuntime
import Darwin
import DiagnosticsCore
import Foundation
import LanCore
import LifecycleCore
import NetWatchCore
import RoutingCore
import SandboxCore
import ServerCore
import StateCore
import SysNetCore
import NukeroSchema

/// Native Swift CLI entrypoint (`/usr/local/bin/nukero`).
///
/// Owns all Nukero CLI commands: `status`, `test`, `on`, `off`, `pause`, `pause-watcher`,
/// `dns-sync`, `resume-if-expired`, `failover`, `lan`, `rules`, `explain`, `logs`, `server`,
/// `run`, `shell`, `watch`, `audit-probe`, and root-only `internal`.
/// All unhandled errors are routed through `SecretRedactor` into `/var/log/nukero-cli.log` (0600).
enum CLIError: Error, CustomStringConvertible {
    case unknownCommand(String)
    case usage(String)

    var description: String {
        switch self {
        case .unknownCommand(let cmd):
            return "Unknown command: \(cmd)"
        case .usage(let msg):
            return msg
        }
    }
}

private func appendRedactedCrashLog(_ message: String, paths: NukeroPaths = .system) {
    let redacted = SecretRedactor.redact(message)
    let ts = ISO8601DateFormatter().string(from: Date())
    let line = "[\(ts)] \(redacted)\n"
    guard geteuid() == 0 else { return }
    LogRotation.rotateDaemonLogIfNeeded(path: paths.logCliPath)
    let fd = open(paths.logCliPath, O_WRONLY | O_CREAT | O_APPEND | O_NOFOLLOW | O_CLOEXEC, 0o600)
    guard fd >= 0 else { return }
    _ = fchmod(fd, 0o600)
    let data = Data(line.utf8)
    data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        var offset = 0
        while offset < raw.count {
            let n = Darwin.write(fd, base.advanced(by: offset), raw.count - offset)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            offset += n
        }
    }
    close(fd)
}

private func writeStderr(_ text: String) {
    let data = Data((text + "\n").utf8)
    data.withUnsafeBytes { raw in
        guard let base = raw.baseAddress else { return }
        var offset = 0
        while offset < raw.count {
            let n = Darwin.write(STDERR_FILENO, base.advanced(by: offset), raw.count - offset)
            if n < 0 {
                if errno == EINTR { continue }
                break
            }
            if n == 0 { break }
            offset += n
        }
    }
}

private func printJSON(_ value: JSONValue, pretty: Bool = true) throws {
    let data = try value.encodeData(pretty: pretty, sortedKeys: false)
    let text = String(decoding: data, as: UTF8.self)
    print(text)
}

private func writeJSONError(_ message: String) {
    let safe = SecretRedactor.redact(message)
    let errVal: JSONValue = .object([
        "status": .string("error"),
        "message": .string(safe),
    ])
    if let data = try? errVal.encodeData(pretty: false, sortedKeys: false) {
        writeStderr(String(decoding: data, as: UTF8.self))
    } else {
        writeStderr("{\"status\": \"error\", \"message\": \"internal error\"}")
    }
}

// MARK: - Subcommands

/// `nukero reference <acquire --yes --json | clear --json>`: explicit, consented reference (provider) IP.
/// Not a state mutation (no StateLock): the probe runs in the GID 890 bypass worker and the result
/// lives only in `/var/run/nukero/reference_ip.json` (0600, valid for the current network, 1 h).
private func runReference(_ args: [String]) throws -> Int32 {
    let usage = "Usage: nukero reference <acquire --yes | clear> [--json]"
    guard let action = args.first, action == "acquire" || action == "clear" else {
        throw CLIError.usage(usage)
    }
    var yes = false
    var json = false
    for a in args.dropFirst() {
        if a == "--yes" { yes = true } else if a == "--json" { json = true } else { throw CLIError.usage(usage) }
    }
    func emit(_ obj: [String: JSONValue], code: Int32) throws -> Int32 {
        if json {
            try printJSON(.object(obj), pretty: false)
        } else {
            print(obj["message"]?.stringValue ?? (code == 0 ? "ok" : "error"))
        }
        return code
    }
    if action == "clear" {
        ReferenceIPStore.clear()
        return try emit(["status": .string("ok"), "message": .string("Reference IP cleared")], code: 0)
    }
    guard yes else {
        return try emit([
            "status": .string("consent_required"),
            "message": .string("This sends your REAL IP address to an external service (api.ipify.org). Re-run with --yes to agree."),
        ], code: 2)
    }
    guard geteuid() == 0 else {
        return try emit(["status": .string("error"), "message": .string("Run with sudo")], code: 1)
    }
    let client = BypassProbeClient()
    do {
        let rec = try ReferenceIPStore.acquire(
            fetch: { client.fetchPhysicalEgressIP() },
            tunnelEgress: { TunnelEgressProbe.currentIP() }
        )
        return try emit([
            "status": .string("ok"),
            "message": .string("Reference IP obtained (valid for this network, 1 hour)"),
            "obtainedAt": .double(rec.obtainedAt),
        ], code: 0)
    } catch {
        return try emit(["status": .string("error"), "message": .string("\(error)")], code: 1)
    }
}

private func runFailover(_ args: [String]) throws -> Int32 {
    let usage = "Usage: nukero failover [on|off|status|failback on|failback off|backups --stdin] [--json]"
    if args.first == "backups" {
        return try runFailoverBackups(Array(args.dropFirst()), usage: usage)
    }
    var action = "status"
    var actionSet = false
    var isJSON = false
    var failbackValue: Bool?

    var index = 0
    while index < args.count {
        let arg = args[index]
        if arg == "--json" {
            isJSON = true
        } else if arg == "--help" || arg == "-h" {
            print(usage)
            return 0
        } else if !actionSet && (arg == "on" || arg == "off" || arg == "status") {
            action = arg
            actionSet = true
        } else if !actionSet && arg == "failback", index + 1 < args.count,
                  args[index + 1] == "on" || args[index + 1] == "off" {
            action = "failback"
            failbackValue = (args[index + 1] == "on")
            actionSet = true
            index += 1
        } else {
            throw CLIError.usage(usage)
        }
        index += 1
    }

    if action == "failback", let failback = failbackValue {
        do {
            try StateLock.withLock(timeout: 15.0) {
                try FailoverSettings.writeFailback(failback)
            }
        } catch {
            writeJSONError("Failed saving failback setting: \(error)")
            return 1
        }
        try printJSON(.object(["status": .string("ok"), "failback": .bool(failback)]), pretty: false)
        return 0
    }

    if action == "on" || action == "off" {
        let enabled = (action == "on")
        do {
            try StateLock.withLock(timeout: 15.0) {
                try FailoverSettings.writeEnabled(enabled)
            }
        } catch {
            writeJSONError("Failed saving failover setting: \(error)")
            return 1
        }
        try printJSON(.object(["status": .string("ok"), "enabled": .bool(enabled)]), pretty: false)
        return 0
    }

    let block = FailoverSettings.statusBlock()
    if isJSON {
        try printJSON(block, pretty: true)
        return 0
    }
    let enabled = block["enabled"]?.boolValue ?? true
    print("Autofailover: \(enabled ? "on" : "off")")
    print("  automatic failback: \((block["failback"]?.boolValue ?? true) ? "on" : "off")")
    if let state = block["state"]?.objectValue {
        let phase = state["phase"]?.stringValue ?? "idle"
        print("  phase: \(phase)")
        if let sw = state["lastSwitch"]?.objectValue {
            let reason = sw["reason"]?.stringValue ?? ""
            let fromId = sw["fromServerId"]?.stringValue ?? "None"
            let toId = sw["toServerId"]?.stringValue ?? "None"
            let at = sw["at"]?.intValue ?? 0
            print("  last switch: \(reason) \(fromId) -> \(toId) at \(at)")
        }
    } else if !FileManager.default.fileExists(atPath: NukeroPaths.system.failoverStatePath) {
        print("  netwatch has not published a state yet")
    }
    return 0
}

/// `nukero failover backups --stdin`: the owner's backup server order (`null` = automatic) and the
/// servers excluded from automatic failover, as `{"order": [ids] | null, "excluded": [ids]}`.
private func runFailoverBackups(_ args: [String], usage: String) throws -> Int32 {
    var useStdin = false
    for arg in args {
        if arg == "--stdin" {
            useStdin = true
        } else if arg == "--json" {
            continue
        } else if arg == "--help" || arg == "-h" {
            print(usage)
            return 0
        } else {
            throw CLIError.usage(usage)
        }
    }
    guard useStdin else { throw CLIError.usage(usage) }
    let raw: String
    do {
        raw = try BoundedStdin.read(maxBytes: 256 * 1024)
    } catch {
        writeJSONError("Failed reading backup servers: \(error)")
        return 1
    }
    let saved: (order: [String]?, excluded: [String])
    do {
        saved = try StateLock.withLock(timeout: 15.0) {
            let store = try ServerStore.load()
            let knownIds = Set((store["servers"]?.arrayValue ?? []).compactMap { $0.objectValue?["id"]?.stringValue })
            let request = try FailoverSettings.parseBackupsRequest(raw, knownIds: knownIds)
            try FailoverSettings.writeBackups(order: request.order, excluded: request.excluded)
            return request
        }
    } catch let error as FailoverSettings.BackupsRequestError {
        writeJSONError(error.description)
        return 1
    } catch {
        writeJSONError("Failed saving backup servers: \(error)")
        return 1
    }
    try printJSON(.object([
        "status": .string("ok"),
        "order": saved.order.map { .array($0.map(JSONValue.string)) } ?? .null,
        "excluded": .array(saved.excluded.map(JSONValue.string)),
    ]), pretty: false)
    return 0
}

private func runLan(_ args: [String]) throws -> Int32 {
    guard let sub = args.first else {
        print("Usage: nukero lan <status|discover|apply> [options]")
        return 1
    }
    let rest = Array(args.dropFirst())

    switch sub {
    case "--help", "-h":
        print("Usage: nukero lan <status|discover|apply> [options]")
        return 0

    case "status":
        var isJSON = false
        for arg in rest {
            if arg == "--json" { isJSON = true }
            else { throw CLIError.usage("Usage: nukero lan status [--json]") }
        }
        let st = LanAllowStore.status()
        if isJSON {
            try printJSON(LanAllowStore.statusJSON(st), pretty: true)
            return 0
        }
        print("GID 888 LAN Allowlist: \(st.enabled ? "ENABLED" : "DISABLED")")
        print("Default Gateway:       \(st.defaultGateway ?? "N/A")")
        print("Configured Hosts (\(st.hosts.count)):")
        for h in st.hosts {
            let lbl = h.label.isEmpty ? "" : " — \(h.label)"
            print("  - \(h.ip)\(lbl)")
        }
        print("Active PF Table IPs:   \(st.activePfIps.isEmpty ? "none" : st.activePfIps.joined(separator: ", "))")
        return 0

    case "discover":
        var isJSON = false
        for arg in rest {
            if arg == "--json" { isJSON = true }
            else { throw CLIError.usage("Usage: nukero lan discover [--json]") }
        }
        // Read-only discovery: runs as root WITHOUT StateLock.
        let resp = LanDiscovery.discoverDevices()
        if isJSON {
            try printJSON(LanDiscovery.discoverResponseJSON(resp), pretty: true)
            return 0
        }
        print("Interface: \(resp.interface ?? "N/A") | Subnet: \(resp.subnet ?? "N/A")")
        print("Discovered Devices (\(resp.devices.count)):")
        for d in resp.devices {
            let lbl = !d.suggestedLabel.isEmpty ? d.suggestedLabel : (d.hostname ?? d.vendor ?? "")
            let svc = d.services.isEmpty ? "" : " [\(d.services.joined(separator: ", "))]"
            print("  - \(d.ip)\(lbl.isEmpty ? "" : " — \(lbl)")\(svc)")
        }
        return 0

    case "apply":
        var useStdin = false
        var inputPath: String? = nil
        for arg in rest {
            if arg == "--stdin" {
                useStdin = true
            } else if inputPath == nil && !arg.hasPrefix("-") {
                inputPath = arg
            } else {
                throw CLIError.usage("Usage: nukero lan apply [--stdin | <path>]")
            }
        }
        let validated: LanAllowApplyPayload
        do {
            let rawText: String
            if useStdin {
                rawText = try BoundedStdin.read()
            } else {
                guard let path = inputPath, FileManager.default.fileExists(atPath: path) else {
                    throw LanAllowStore.ValidationError.message("LAN allowlist file not found at \(inputPath ?? "None")")
                }
                rawText = try String(contentsOfFile: path, encoding: .utf8)
            }
            let parsed = try JSONValue.parse(string: rawText)
            validated = try LanAllowStore.validatePayload(parsed)
        } catch {
            writeJSONError("Invalid LAN allowlist input: \(error)")
            return 1
        }

        do {
            let resp = try LanAllowStore.apply(validated)
            try printJSON(.object([
                "status": .string(resp.status),
                "enabled": .bool(resp.enabled),
                "hosts": .array(resp.hosts.map { .object(["ip": .string($0.ip), "label": .string($0.label)]) }),
                "activePfIps": .array(resp.activePfIps.map(JSONValue.string)),
            ]), pretty: false)
            return 0
        } catch {
            writeJSONError("\(error)")
            return 1
        }

    default:
        throw CLIError.usage("Usage: nukero lan <status|discover|apply> [options]")
    }
}

private func runRules(_ args: [String]) throws -> Int32 {
    guard let sub = args.first else {
        print("Usage: nukero rules <get|apply> [options]")
        return 1
    }
    let rest = Array(args.dropFirst())

    switch sub {
    case "--help", "-h":
        print("Usage: nukero rules <get|apply> [options]")
        return 0

    case "get":
        if !rest.isEmpty {
            throw CLIError.usage("Usage: nukero rules get")
        }
        let (rules, warning) = SingBoxBuilder.readRules(createIfMissing: true)
        if let warning {
            writeStderr("[!] Warning: \(warning)")
        }
        try printJSON(rules, pretty: true)
        return 0

    case "apply":
        var useStdin = false
        var inputPath: String? = nil
        for arg in rest {
            if arg == "--stdin" {
                useStdin = true
            } else if inputPath == nil && !arg.hasPrefix("-") {
                inputPath = arg
            } else {
                throw CLIError.usage("Usage: nukero rules apply [--stdin | <path>]")
            }
        }

        let newRules: JSONValue
        do {
            let rawText: String
            if useStdin {
                rawText = try BoundedStdin.read()
            } else {
                guard let path = inputPath, FileManager.default.fileExists(atPath: path) else {
                    throw SingBoxBuilder.RoutingError.message("Rules file not found at \(inputPath ?? "None")")
                }
                rawText = try String(contentsOfFile: path, encoding: .utf8)
            }
            newRules = try JSONValue.parse(string: rawText)
        } catch {
            writeJSONError("Failed reading rules input: \(error)")
            return 1
        }

        do {
            try SingBoxBuilder.applyRules(newRules)
            try printJSON(.object([
                "status": .string("ok"),
                "message": .string("Rules applied, DNS cache flushed, and sing-box updated successfully"),
            ]), pretty: false)
            return 0
        } catch {
            writeJSONError("\(error)")
            return 1
        }

    default:
        throw CLIError.usage("Usage: nukero rules <get|apply> [options]")
    }
}

private func runExplain(_ args: [String]) throws -> Int32 {
    var target: String? = nil
    var isJSON = false

    for arg in args {
        if arg == "--json" {
            isJSON = true
        } else if arg == "--help" || arg == "-h" {
            print("Usage: nukero explain <target> [--json]")
            return 0
        } else if target == nil {
            target = arg
        } else {
            throw CLIError.usage("Usage: nukero explain <target> [--json]")
        }
    }

    guard let target else {
        throw CLIError.usage("Usage: nukero explain <target> [--json]")
    }

    let (rules, _) = SingBoxBuilder.readRules(createIfMissing: false)
    let result = DomainRules.explain(target: target, rules: rules)

    if isJSON {
        try printJSON(result, pretty: true)
        return 0
    }

    let t = result["target"]?.stringValue ?? target
    let tType = result["targetType"]?.stringValue ?? "domain"
    let norm = result["normalizedTarget"]?.stringValue ?? ""
    let mode = result["policyMode"]?.stringValue ?? "static"
    let note = result["note"]?.stringValue ?? ""
    let pfNormal = result["pfLayers"]?["normalSession"]?.stringValue ?? ""
    let pfSandbox = result["pfLayers"]?["sandboxSession"]?.stringValue ?? ""
    let action = result["resolvedAction"]?.stringValue ?? "proxy"
    let outbound = result["resolvedOutbound"]?.stringValue ?? "xray-upstream"
    let dns = result["resolvedDns"]?.stringValue ?? "dns-remote"

    print("\n=== 🧭 Nukero Explain Routing (Static Policy) ===")
    print("Target:      \(t) (\(tType) -> \(norm))")
    print("Policy Mode: \(mode) — \(note)")
    print("PF Normal:   \(pfNormal)")
    print("PF Sandbox:  \(pfSandbox)")
    if let winner = result["winningRule"], winner != .null,
       let wData = try? winner.encodeData(pretty: false, sortedKeys: false) {
        print("Winner Rule: \(String(decoding: wData, as: UTF8.self))")
    } else {
        print("Winner Rule: None (fallback -> final: \(outbound))")
    }
    if let shadowed = result["shadowedRules"]?.arrayValue, !shadowed.isEmpty {
        print("Shadowed:    \(shadowed.count) less-specific rule(s):")
        for sr in shadowed {
            if let d = try? sr.encodeData(pretty: false, sortedKeys: false) {
                print("             - \(String(decoding: d, as: UTF8.self))")
            }
        }
    }
    print("Decision:    action=\(action), outbound=\(outbound), dns=\(dns)\n")
    return 0
}

private func runLogs(_ args: [String]) throws -> Int32 {
    // Strictly accept only `--json` (zero arbitrary file or line arguments).
    var isJSON = false
    for arg in args {
        if arg == "--json" {
            isJSON = true
        } else if arg == "--help" || arg == "-h" {
            print("Usage: nukero logs [--json]")
            return 0
        } else {
            throw CLIError.usage("Usage: nukero logs [--json]")
        }
    }

    let report = LogTailer.buildLogsReport()
    if isJSON {
        try printJSON(report, pretty: true)
        return 0
    }

    if let logs = report["logs"]?.objectValue {
        for key in ["singbox", "xray", "pf", "netwatch", "awg"] {
            if let content = logs[key]?.stringValue {
                print("=== LOG: \(key) ===\n\(content)\n")
            }
        }
    }
    if let system = report["system"]?.objectValue {
        for key in ["pfRules", "dns", "utun"] {
            if let content = system[key]?.stringValue {
                print("=== SYSTEM: \(key) ===\n\(content)\n")
            }
        }
    }
    return 0
}

private func emitServerOutcome(_ out: ServerCommands.CommandOutput, pretty: Bool = true) throws -> Int32 {
    if out.isError {
        if let data = try? out.payload.encodeData(pretty: pretty, sortedKeys: false) {
            writeStderr(String(decoding: data, as: UTF8.self))
        } else {
            writeStderr("{\"status\": \"error\", \"message\": \"internal error\"}")
        }
        return out.exitCode
    }
    try printJSON(out.payload, pretty: pretty)
    return out.exitCode
}

private func readServerInputArgs(_ args: [String], usage: String, maxStdinBytes: Int = NukeroConstants.maxStdinBytes) throws -> (raw: String, fromStdin: Bool, path: String?) {
    var useStdin = false
    var inputPath: String? = nil
    for arg in args {
        if arg == "--stdin" {
            useStdin = true
        } else if arg == "--help" || arg == "-h" {
            throw CLIError.usage(usage)
        } else if inputPath == nil && !arg.hasPrefix("-") {
            inputPath = arg
        } else {
            throw CLIError.usage(usage)
        }
    }
    if useStdin {
        let raw = try BoundedStdin.read(maxBytes: maxStdinBytes)
        return (raw, true, nil)
    }
    guard let path = inputPath, FileManager.default.fileExists(atPath: path) else {
        throw ServerCoreError.message("Configuration file not found at \(inputPath ?? "None")")
    }
    let raw = try String(contentsOfFile: path, encoding: .utf8)
    return (raw, false, path)
}

private func runServer(_ args: [String]) throws -> Int32 {
    guard let sub = args.first else {
        print("Usage: nukero server <list|import|import-vless|activate|delete|update|sync-pf|ping> [options]")
        return 1
    }
    let rest = Array(args.dropFirst())

    switch sub {
    case "--help", "-h":
        print("Usage: nukero server <list|import|import-vless|activate|delete|update|sync-pf|ping> [options]")
        return 0

    case "list":
        var isJSON = false
        for arg in rest {
            if arg == "--json" { isJSON = true }
            else if arg == "--help" || arg == "-h" {
                print("Usage: nukero server list [--json]")
                return 0
            } else {
                throw CLIError.usage("Usage: nukero server list [--json]")
            }
        }
        let servers = try ServerCommands.listServers()
        if isJSON {
            try printJSON(.array(servers), pretty: true)
            return 0
        }
        print("\n=== 🌐 Nukero Configured Upstream Servers ===\n")
        if servers.isEmpty {
            print("  (No servers configured)")
        }
        for item in servers {
            guard let s = item.objectValue else { continue }
            let isActive = s["isActive"]?.boolValue ?? false
            let activeMark = isActive ? "[ACTIVE]" : "        "
            let name = s["name"]?.stringValue ?? "Unnamed"
            let id = s["id"]?.stringValue ?? ""
            let proto = (s["protocol"]?.stringValue ?? "vless").uppercased()
            let host = s["host"]?.stringValue ?? ""
            let port = s["port"]?.intValue ?? 443
            let transport = s["transport"]?.stringValue ?? "tcp"
            let security = s["security"]?.stringValue ?? "none"
            let sni = s["sni"]?.stringValue ?? ""
            let flow = s["flow"]?.stringValue ?? ""
            let relayName = s["relayServerName"]?.stringValue ?? ""
            let pinned = s["tlsPinned"]?.boolValue ?? false
            let insecureIgnored = s["tlsInsecureIgnored"]?.boolValue ?? false
            print("  \(activeMark) \(name)")
            print("           ID:        \(id)")
            print("           Protocol:  \(proto)")
            print("           Address:   \(host):\(port)")
            print("           Transport: \(transport) (\(security))")
            if !sni.isEmpty { print("           SNI:       \(sni)") }
            if !flow.isEmpty { print("           Flow:      \(flow)") }
            if !relayName.isEmpty { print("           Relay:     \(relayName)") }
            if pinned { print("           TLS:       certificate pinned (pinnedPeerCertSha256)") }
            if insecureIgnored { print("           Warning:   link asked to skip TLS verification; Xray 26 verifies anyway (add pcs=<SHA-256> for a self-signed certificate)") }
            print()
        }
        return 0

    case "import", "import-vless":
        let input: (raw: String, fromStdin: Bool, path: String?)
        do {
            input = try readServerInputArgs(rest, usage: "Usage: nukero server \(sub) [--stdin | <path>]")
        } catch let cliErr as CLIError {
            throw cliErr
        } catch {
            writeJSONError("Failed reading server configuration: \(error)")
            return 1
        }
        let out = ServerCommands.importServer(
            rawInput: input.raw,
            sourcePath: input.path,
            fromStdin: input.fromStdin
        )
        return try emitServerOutcome(out, pretty: !out.isError)

    case "activate":
        var useStdin = false
        var positionalId: String? = nil
        for arg in rest {
            if arg == "--stdin" {
                useStdin = true
            } else if arg == "--help" || arg == "-h" {
                print("Usage: nukero server activate [--stdin | <server_id>]")
                return 0
            } else if positionalId == nil && !arg.hasPrefix("-") {
                positionalId = arg
            } else {
                throw CLIError.usage("Usage: nukero server activate [--stdin | <server_id>]")
            }
        }
        let rawInput: String
        do {
            rawInput = useStdin ? try BoundedStdin.read(maxBytes: 4096) : (positionalId ?? "")
        } catch {
            writeJSONError("\(error)")
            return 1
        }
        let out = ServerCommands.activateServer(rawInput: rawInput, fromStdin: useStdin)
        return try emitServerOutcome(out, pretty: true)

    case "delete":
        var useStdin = false
        var positionalId: String? = nil
        for arg in rest {
            if arg == "--stdin" {
                useStdin = true
            } else if arg == "--help" || arg == "-h" {
                print("Usage: nukero server delete [--stdin | <server_id>]")
                return 0
            } else if positionalId == nil && !arg.hasPrefix("-") {
                positionalId = arg
            } else {
                throw CLIError.usage("Usage: nukero server delete [--stdin | <server_id>]")
            }
        }
        let rawId: String
        do {
            rawId = useStdin ? try BoundedStdin.read(maxBytes: 4096) : (positionalId ?? "")
        } catch {
            writeJSONError("Failed deleting server profile: \(error)")
            return 1
        }
        let out = ServerCommands.deleteServer(rawId: rawId)
        return try emitServerOutcome(out, pretty: !out.isError)

    case "update":
        let input: (raw: String, fromStdin: Bool, path: String?)
        do {
            input = try readServerInputArgs(rest, usage: "Usage: nukero server update [--stdin | <path>]")
        } catch let cliErr as CLIError {
            throw cliErr
        } catch {
            writeJSONError("Failed to parse Xray JSON config: \(error)")
            return 1
        }
        let out = ServerCommands.updateServer(rawJSON: input.raw)
        return try emitServerOutcome(out, pretty: false)

    case "sub-list":
        var isJSON = false
        for arg in rest {
            if arg == "--json" { isJSON = true }
            else if arg == "--help" || arg == "-h" {
                print("Usage: nukero server sub-list [--json]")
                return 0
            } else {
                throw CLIError.usage("Usage: nukero server sub-list [--json]")
            }
        }
        let subs = try SubscriptionCommands.listSubscriptions()
        if isJSON {
            try printJSON(.array(subs), pretty: true)
            return 0
        }
        if subs.isEmpty {
            print("No subscriptions configured.")
            return 0
        }
        for item in subs {
            guard let obj = item.objectValue else { continue }
            let name = obj["name"]?.stringValue ?? "Subscription"
            let host = obj["urlHost"]?.stringValue ?? ""
            let count = obj["serverCount"]?.intValue ?? 0
            print("- \(name) (\(host)) — \(count) servers")
        }
        return 0

    case "sub-import":
        var useStdin = false
        for arg in rest {
            if arg == "--stdin" { useStdin = true }
            else if arg == "--help" || arg == "-h" {
                print("Usage: nukero server sub-import --stdin")
                return 0
            } else {
                throw CLIError.usage("Usage: nukero server sub-import --stdin")
            }
        }
        guard useStdin else {
            throw CLIError.usage("Usage: nukero server sub-import --stdin")
        }
        let rawInput = try BoundedStdin.read(maxBytes: 8192)
        let out = SubscriptionCommands.importSubscription(rawInput: rawInput)
        return try emitServerOutcome(out, pretty: !out.isError)

    case "sub-refresh":
        var useStdin = false
        for arg in rest {
            if arg == "--stdin" { useStdin = true }
            else if arg == "--help" || arg == "-h" {
                print("Usage: nukero server sub-refresh --stdin")
                return 0
            } else {
                throw CLIError.usage("Usage: nukero server sub-refresh --stdin")
            }
        }
        guard useStdin else {
            throw CLIError.usage("Usage: nukero server sub-refresh --stdin")
        }
        let rawInput = try BoundedStdin.read(maxBytes: 4096)
        let out = SubscriptionCommands.refreshSubscription(rawInput: rawInput)
        return try emitServerOutcome(out, pretty: !out.isError)

    case "sub-delete":
        var useStdin = false
        for arg in rest {
            if arg == "--stdin" { useStdin = true }
            else if arg == "--help" || arg == "-h" {
                print("Usage: nukero server sub-delete --stdin")
                return 0
            } else {
                throw CLIError.usage("Usage: nukero server sub-delete --stdin")
            }
        }
        guard useStdin else {
            throw CLIError.usage("Usage: nukero server sub-delete --stdin")
        }
        let rawInput = try BoundedStdin.read(maxBytes: 4096)
        let out = SubscriptionCommands.deleteSubscription(rawInput: rawInput)
        return try emitServerOutcome(out, pretty: !out.isError)

    case "export":
        var useStdin = false
        for arg in rest {
            if arg == "--stdin" { useStdin = true }
            else if arg == "--help" || arg == "-h" {
                print("Usage: nukero server export --stdin")
                return 0
            } else {
                throw CLIError.usage("Usage: nukero server export --stdin")
            }
        }
        guard useStdin else {
            throw CLIError.usage("Usage: nukero server export --stdin")
        }
        let rawInput = try BoundedStdin.read(maxBytes: 4096)
        let out = ServerCommands.exportServer(rawInput: rawInput)
        return try emitServerOutcome(out, pretty: !out.isError)

    case "sync-pf":
        for arg in rest {
            if arg == "--help" || arg == "-h" {
                print("Usage: nukero server sync-pf")
                return 0
            }
            throw CLIError.usage("Usage: nukero server sync-pf")
        }
        let out = ServerCommands.syncPF()
        return try emitServerOutcome(out, pretty: false)

    case "ping":
        // `--stdin` takes `{"target":"gstatic|cloudflare","timeoutSec":5..15}` (PingSettings,
        // strict: a closed target list, no free-text URL). Read-only: no StateLock.
        let usage = "Usage: nukero server ping [--json] [--stdin]"
        var isJSON = false
        var fromStdin = false
        for arg in rest {
            if arg == "--json" { isJSON = true }
            else if arg == "--stdin" { fromStdin = true }
            else if arg == "--help" || arg == "-h" {
                print(usage)
                return 0
            } else {
                throw CLIError.usage(usage)
            }
        }
        var settings: PingSettings? = nil
        if fromStdin {
            let raw = try BoundedStdin.read(maxBytes: 4096)
            do {
                settings = try PingSettings.parseStrict(Data(raw.utf8))
            } catch {
                throw CLIError.usage("Invalid ping settings: \(error)")
            }
        }
        let store = try ServerStore.load()
        let servers = (store["servers"]?.arrayValue ?? []).compactMap { $0.objectValue }
        let activeId = store["activeId"]?.stringValue ?? ""
        let results = ServerCommands.pingServers(servers: servers, activeId: activeId, settings: settings)
        if isJSON {
            try printJSON(.array(results), pretty: true)
            return 0
        }
        for item in results {
            guard let obj = item.objectValue else { continue }
            let name = obj["name"]?.stringValue ?? "Unnamed"
            let host = obj["host"]?.stringValue ?? ""
            let port = obj["port"]?.intValue ?? 443
            let reachable = obj["reachable"]?.boolValue ?? false
            let latStr: String
            if reachable, let ms = obj["latencyMs"]?.intValue {
                latStr = "\(ms) ms"
            } else if reachable {
                latStr = "OK"
            } else {
                latStr = "FAIL (\(obj["error"]?.stringValue ?? "unreachable"))"
            }
            print("  • \(name) (\(host):\(port)): \(latStr)")
        }
        return 0

    default:
        throw CLIError.usage("Usage: nukero server <list|import|import-vless|activate|delete|update|sync-pf|ping> [options]")
    }
}

private func runBackup(_ args: [String]) throws -> Int32 {
    guard let sub = args.first else {
        throw CLIError.usage("Usage: nukero backup <export|restore> --stdin")
    }
    let rest = Array(args.dropFirst())
    let useStdin = rest.contains("--stdin")
    guard useStdin else {
        throw CLIError.usage("Usage: nukero backup \(sub) --stdin")
    }
    switch sub {
    case "export":
        let rawInput = try BoundedStdin.read(maxBytes: BackupLimits.exportRequest)
        let out = BackupArchive.exportBackup(rawInput: rawInput)
        return try emitServerOutcome(out, pretty: !out.isError)
    case "restore":
        let rawInput = try BoundedStdin.read(maxBytes: BackupLimits.restoreRequest)
        let out = BackupArchive.restoreBackup(rawInput: rawInput)
        return try emitServerOutcome(out, pretty: !out.isError)
    default:
        throw CLIError.usage("Usage: nukero backup <export|restore> --stdin")
    }
}

private func runInternal(_ args: [String]) throws -> Int32 {
    guard geteuid() == 0 else {
        writeStderr("Error: 'nukero internal' requires root privileges")
        return 1
    }
    guard let sub = args.first else {
        throw CLIError.usage("Usage: nukero internal <render-configs|normalize-xray|active-engine|sync-awg|gen-secret>")
    }
    let rest = Array(args.dropFirst())

    switch sub {
    case "migrate-store":
        guard rest.isEmpty else { throw CLIError.usage("Usage: nukero internal migrate-store") }
        try ServerStore.migrate()
        return 0
    case "render-configs":
        if !rest.isEmpty {
            throw CLIError.usage("Usage: nukero internal render-configs")
        }
        try SingBoxBuilder.renderConfigs()
        return 0
    case "normalize-xray":
        if !rest.isEmpty {
            throw CLIError.usage("Usage: nukero internal normalize-xray")
        }
        let status = try XrayConfigBuilder.normalizeInstalledXrayFile()
        print(status)
        return 0
    case "active-engine":
        if !rest.isEmpty {
            throw CLIError.usage("Usage: nukero internal active-engine")
        }
        print(UpstreamEngineRegistry.activeEngine().rawValue)
        return 0
    case "sync-awg":
        if !rest.isEmpty {
            throw CLIError.usage("Usage: nukero internal sync-awg")
        }
        let (ok, status) = ServerCommands.internalSyncAWG()
        print(status)
        return ok ? 0 : 1
    case "gen-secret":
        if !rest.isEmpty {
            throw CLIError.usage("Usage: nukero internal gen-secret")
        }
        let token = ApiSecretStore.getOrCreate(paths: .system)
        guard !token.isEmpty, FileManager.default.fileExists(atPath: NukeroPaths.system.apiSecretPath) else {
            writeStderr("Error: failed to initialize api_secret")
            return 1
        }
        return 0
    default:
        throw CLIError.unknownCommand("internal \(sub)")
    }
}

private func emitLifecycleOutcome(_ out: LifecycleOutput) -> Int32 {
    if !out.stdout.isEmpty {
        print(out.stdout)
    }
    if !out.stderr.isEmpty {
        writeStderr(out.stderr)
    }
    return out.exitCode
}

private func runOn(_ args: [String]) throws -> Int32 {
    var force = false
    for arg in args {
        if arg == "--force" {
            force = true
        } else if arg == "--help" || arg == "-h" {
            print("Usage: nukero on [--force]")
            return 0
        } else {
            throw CLIError.usage("Usage: nukero on [--force]")
        }
    }
    return emitLifecycleOutcome(LifecycleController.turnOn(force: force))
}

private func runOff(_ args: [String]) throws -> Int32 {
    for arg in args {
        if arg == "--help" || arg == "-h" {
            print("Usage: nukero off")
            return 0
        }
        throw CLIError.usage("Usage: nukero off")
    }
    return emitLifecycleOutcome(LifecycleController.turnOff())
}

private func runDnsSync(_ args: [String]) throws -> Int32 {
    for arg in args {
        if arg == "--help" || arg == "-h" {
            print("Usage: nukero dns-sync")
            return 0
        }
        throw CLIError.usage("Usage: nukero dns-sync")
    }
    return emitLifecycleOutcome(LifecycleController.dnsSync())
}

private func runResumeIfExpired(_ args: [String]) throws -> Int32 {
    for arg in args {
        if arg == "--help" || arg == "-h" {
            print("Usage: nukero resume-if-expired")
            return 0
        }
        throw CLIError.usage("Usage: nukero resume-if-expired")
    }
    return emitLifecycleOutcome(LifecycleController.resumeIfExpired())
}

private func runPause(_ args: [String]) throws -> Int32 {
    guard let first = args.first else {
        throw CLIError.usage("Usage: nukero pause <seconds>")
    }
    if first == "--help" || first == "-h" {
        print("Usage: nukero pause <seconds>")
        return 0
    }
    guard args.count == 1 else {
        throw CLIError.usage("Usage: nukero pause <seconds>")
    }
    guard let seconds = Int(first) else {
        writeJSONError("Invalid pause duration")
        return 1
    }
    return emitLifecycleOutcome(LifecycleController.pause(seconds: seconds))
}

private func runStatus(_ args: [String]) throws -> Int32 {
    var isJSON = false
    var isFast = false
    for arg in args {
        if arg == "--json" {
            isJSON = true
        } else if arg == "--fast" {
            isFast = true
        } else if arg == "--help" || arg == "-h" {
            print("Usage: nukero status [--json] [--fast]")
            return 0
        } else {
            throw CLIError.usage("Usage: nukero status [--json] [--fast]")
        }
    }
    let out = StatusReporter.collect(fast: isFast, includeHumanText: !isJSON)
    if isJSON {
        try printJSON(out.json, pretty: true)
    } else {
        print(out.humanText)
    }
    return out.exitCode
}

private func runTest(_ args: [String]) throws -> Int32 {
    var isJSON = false
    for arg in args {
        if arg == "--json" {
            isJSON = true
        } else if arg == "--help" || arg == "-h" {
            print("Usage: nukero test [--json]")
            return 0
        } else {
            throw CLIError.usage("Usage: nukero test [--json]")
        }
    }
    let out = AuditRunner.run(includeHumanText: !isJSON)
    if isJSON {
        let enc = JSONEncoder()
        enc.outputFormatting = [.prettyPrinted]
        let data = try enc.encode(out.report)
        print(String(decoding: data, as: UTF8.self))
    } else {
        print(out.humanText)
    }
    return out.exitCode
}

private func runSandboxRun(_ args: [String]) throws -> Int32 {
    var noSocks = false
    var cmdArgs: [String] = []
    var parsingFlags = true

    for arg in args {
        if parsingFlags && (arg == "--help" || arg == "-h") {
            print("Usage: nukero run [--no-socks] <command> [args...]")
            return 0
        } else if parsingFlags && arg == "--no-socks" {
            noSocks = true
        } else if parsingFlags && arg == "--" {
            parsingFlags = false
        } else {
            parsingFlags = false
            cmdArgs.append(arg)
        }
    }

    switch SandboxRunner.prepareRun(command: cmdArgs, noSocks: noSocks) {
    case .failure(let err):
        writeStderr(err.description)
        return 1
    case .success(let plan):
        let rc = SandboxRunner.execPlan(plan)
        writeStderr("[!] Error: Failed executing \(plan.helperPath) (errno \(errno))")
        return rc
    }
}

private func runSandboxShell(_ args: [String]) throws -> Int32 {
    var noSocks = false
    for arg in args {
        if arg == "--no-socks" {
            noSocks = true
        } else if arg == "--help" || arg == "-h" {
            print("Usage: nukero shell [--no-socks]")
            return 0
        } else {
            throw CLIError.usage("Usage: nukero shell [--no-socks]")
        }
    }

    switch SandboxRunner.prepareShell(noSocks: noSocks) {
    case .failure(let err):
        writeStderr(err.description)
        return 1
    case .success(let plan):
        let rc = SandboxRunner.execPlan(plan)
        writeStderr("[!] Error: Failed executing \(plan.helperPath) (errno \(errno))")
        return rc
    }
}

private func runWatch(_ args: [String]) throws -> Int32 {
    var interval: TimeInterval = 5.0
    var idx = 0
    while idx < args.count {
        let arg = args[idx]
        if arg == "--help" || arg == "-h" {
            print("Usage: nukero watch [--interval <seconds>]")
            return 0
        } else if arg == "--interval" {
            guard idx + 1 < args.count, let val = Double(args[idx + 1]) else {
                throw CLIError.usage("Usage: nukero watch [--interval <seconds>]")
            }
            interval = val
            idx += 2
            continue
        } else if arg.hasPrefix("--interval="), let val = Double(String(arg.dropFirst("--interval=".count))) {
            interval = val
        } else {
            throw CLIError.usage("Usage: nukero watch [--interval <seconds>]")
        }
        idx += 1
    }
    return SandboxRunner.watch(interval: interval)
}

private func runPauseWatcher(_ args: [String]) -> Int32 {
    return emitLifecycleOutcome(LifecycleController.pauseWatcherNoop())
}

// MARK: - Top-level router

private func runCLI(arguments: [String]) throws -> Int32 {
    guard let first = arguments.first else {
        return try runStatus([])
    }

    let rest = Array(arguments.dropFirst())
    switch first {
    case "--version", "-V", "version":
        print("nukero \(NukeroVersion.current)")
        return 0
    case "--help", "-h", "help":
        print("Nukero CLI \(NukeroVersion.current)")
        print("Usage: nukero <status|test|on|off|pause|dns-sync|resume-if-expired|failover|lan|reference|rules|explain|logs|server|run|shell|watch|internal|--version|--help>")
        return 0
    case "status":
        return try runStatus(rest)
    case "test":
        return try runTest(rest)
    case "audit-probe":
        return AuditProbe.runCLI(rest)
    case "run":
        return try runSandboxRun(rest)
    case "shell":
        return try runSandboxShell(rest)
    case "watch":
        return try runWatch(rest)
    case "on":
        return try runOn(rest)
    case "off":
        return try runOff(rest)
    case "pause":
        return try runPause(rest)
    case "pause-watcher":
        return runPauseWatcher(rest)
    case "dns-sync":
        return try runDnsSync(rest)
    case "resume-if-expired":
        return try runResumeIfExpired(rest)
    case "failover":
        return try runFailover(rest)
    case "reference":
        return try runReference(rest)
    case "lan":
        return try runLan(rest)
    case "rules":
        return try runRules(rest)
    case "explain":
        return try runExplain(rest)
    case "logs":
        return try runLogs(rest)
    case "server":
        return try runServer(rest)
    case "backup":
        return try runBackup(rest)
    case "internal":
        return try runInternal(rest)
    default:
        throw CLIError.unknownCommand(first)
    }
}

signal(SIGPIPE, SIG_IGN)

do {
    let code = try runCLI(arguments: Array(CommandLine.arguments.dropFirst()))
    exit(code)
} catch let cliErr as CLIError {
    let safe = SecretRedactor.redact(cliErr.description)
    writeStderr(safe)
    exit(2)
} catch {
    let safe = SecretRedactor.redact("\(error)")
    appendRedactedCrashLog("Unhandled CLI error: \(safe)")
    writeStderr("Error: \(safe)")
    exit(1)
}
