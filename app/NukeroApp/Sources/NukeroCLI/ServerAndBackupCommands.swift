import CoreRuntime
import Foundation
import NukeroSchema
import ServerCore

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

private let serverUsage = "Usage: nukero server <list|import|import-vless|activate|delete|update|sub-list|sub-import|sub-refresh|sub-delete|export|sync-pf|ping> [options]"

func runServer(_ args: [String]) throws -> Int32 {
    guard let sub = args.first else {
        print(serverUsage)
        return 1
    }
    let rest = Array(args.dropFirst())

    switch sub {
    case "--help", "-h":
        print(serverUsage)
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
        throw CLIError.usage(serverUsage)
    }
}

func runBackup(_ args: [String]) throws -> Int32 {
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
