import BypassProbeCore
import CoreRuntime
import Darwin
import DiagnosticsCore
import Foundation
import NukeroSchema

func runStatus(_ args: [String]) throws -> Int32 {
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

func runTest(_ args: [String]) throws -> Int32 {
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

func runLogs(_ args: [String]) throws -> Int32 {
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

/// `nukero reference <acquire --yes --json | clear --json>`: explicit, consented reference (provider) IP.
/// Not a state mutation (no StateLock): the probe runs in the GID 890 bypass worker and the result
/// lives only in `/var/run/nukero/reference_ip.json` (0600, valid for the current network, 1 h).
func runReference(_ args: [String]) throws -> Int32 {
    let usage = "Usage: nukero reference <acquire --yes | clear> [--json]"
    if args.first == "--help" || args.first == "-h" {
        print(usage)
        return 0
    }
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
        guard ReferenceIPStore.clear() else {
            return try emit(["status": .string("error"), "message": .string("Could not clear reference IP")], code: 1)
        }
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
