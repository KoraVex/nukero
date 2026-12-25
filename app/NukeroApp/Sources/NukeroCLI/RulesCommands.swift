import CoreRuntime
import Foundation
import NukeroSchema
import RoutingCore

func runRules(_ args: [String]) throws -> Int32 {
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

func runExplain(_ args: [String]) throws -> Int32 {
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
