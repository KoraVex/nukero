import CoreRuntime
import Foundation
import NetWatchCore
import NukeroSchema
import ServerCore

func runFailover(_ args: [String]) throws -> Int32 {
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
