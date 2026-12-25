import LifecycleCore

func runOn(_ args: [String]) throws -> Int32 {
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

func runOff(_ args: [String]) throws -> Int32 {
    for arg in args {
        if arg == "--help" || arg == "-h" {
            print("Usage: nukero off")
            return 0
        }
        throw CLIError.usage("Usage: nukero off")
    }
    return emitLifecycleOutcome(LifecycleController.turnOff())
}

func runPause(_ args: [String]) throws -> Int32 {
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

func runPauseWatcher(_ args: [String]) -> Int32 {
    return emitLifecycleOutcome(LifecycleController.pauseWatcherNoop())
}

func runResumeIfExpired(_ args: [String]) throws -> Int32 {
    for arg in args {
        if arg == "--help" || arg == "-h" {
            print("Usage: nukero resume-if-expired")
            return 0
        }
        throw CLIError.usage("Usage: nukero resume-if-expired")
    }
    return emitLifecycleOutcome(LifecycleController.resumeIfExpired())
}

func runDnsSync(_ args: [String]) throws -> Int32 {
    for arg in args {
        if arg == "--help" || arg == "-h" {
            print("Usage: nukero dns-sync")
            return 0
        }
        throw CLIError.usage("Usage: nukero dns-sync")
    }
    return emitLifecycleOutcome(LifecycleController.dnsSync())
}
