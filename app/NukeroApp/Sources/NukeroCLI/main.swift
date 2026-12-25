import Darwin
import DiagnosticsCore
import NukeroSchema

/// Native Swift CLI entrypoint (`/usr/local/bin/nukero`).
///
/// Owns all Nukero CLI commands: `status`, `test`, `on`, `off`, `pause`, `pause-watcher`,
/// `dns-sync`, `resume-if-expired`, `failover`, `lan`, `rules`, `explain`, `logs`, `server`, `backup`,
/// `reference`, `run`, `shell`, `watch`, `audit-probe`, and root-only `internal`.
/// All unhandled errors are routed through `SecretRedactor` into `/var/log/nukero-cli.log` (0600).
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
        print("Usage: nukero <status|test|on|off|pause|dns-sync|resume-if-expired|failover|lan|reference|rules|explain|logs|server|backup|run|shell|watch|internal|--version|--help>")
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
