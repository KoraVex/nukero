import Darwin
import Foundation
import SandboxCore

func runSandboxRun(_ args: [String]) throws -> Int32 {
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

func runSandboxShell(_ args: [String]) throws -> Int32 {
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

func runWatch(_ args: [String]) throws -> Int32 {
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
