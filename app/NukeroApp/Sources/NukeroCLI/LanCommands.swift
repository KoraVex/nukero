import CoreRuntime
import Foundation
import LanCore
import NukeroSchema

func runLan(_ args: [String]) throws -> Int32 {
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
