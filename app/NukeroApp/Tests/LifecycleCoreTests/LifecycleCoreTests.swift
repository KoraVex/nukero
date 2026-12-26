import BypassProbeCore
import CoreRuntime
import Foundation
import LifecycleCore
import RoutingCore
import ServerCore
import StateCore
import SysNetCore
import NukeroSchema
import XCTest

private final class RecordingCommandRunner: CommandRunner, @unchecked Sendable {
    struct Call: Equatable {
        let path: String
        let args: [String]
        let timeout: TimeInterval
    }

    var allowsConcurrentCommands = false
    private let lock = NSLock()
    var calls: [Call] = []
    var handler: ((String, [String], TimeInterval) -> CommandOutput)?

    func run(_ path: String, _ args: [String], timeout: TimeInterval) -> CommandOutput {
        lock.lock()
        defer { lock.unlock() }
        calls.append(Call(path: path, args: args, timeout: timeout))
        if path == "/usr/sbin/networksetup", args.first == "-getdnsservers",
           let write = calls.last(where: { $0.path == path && $0.args.first == "-setdnsservers" && $0.args[1] == args[1] }) {
            return CommandOutput(status: 0, stdout: write.args[2] == "Empty"
                ? "There aren't any DNS Servers set on \(args[1])." : write.args.dropFirst(2).joined(separator: "\n"))
        }
        if let handler {
            if (path as NSString).lastPathComponent == "sudo", args.count >= 2, args[0] == "-n" {
                return handler(args[1], Array(args.dropFirst(2)), timeout)
            }
            return handler(path, args, timeout)
        }
        return CommandOutput(status: 0, stdout: "", stderr: "")
    }
}

private struct StubProber: BypassProbing {
    var resolved: [String: [String]] = [:]
    var direct: [String: [String]] = [:]
    var iface: String? = "en0"

    func resolveHostIPv4(_ host: String) -> [String] {
        if let hit = resolved[host] { return hit }
        if BypassProbeClient.isIPv4Literal(host) { return [host] }
        return []
    }

    func resolveIPv4DirectViaGID890(hostname: String, timeout: TimeInterval) -> [String] {
        if let hit = direct[hostname] { return hit }
        return resolveHostIPv4(hostname)
    }

}

final class LifecycleCoreTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nukero-lifecycle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func writeSampleStore(paths: NukeroPaths, engine: UpstreamEngineKind = .xray) throws {
        let store: String
        if engine == .xray {
            store = """
            {
              "activeId": "srv-1",
              "preferredId": "srv-1",
              "servers": [
                {
                  "id": "srv-1",
                  "name": "Test Xray",
                  "protocol": "vless",
                  "host": "relay.example.com",
                  "resolvedIps": ["203.0.113.10"],
                  "port": 443,
                  "transport": "tcp",
                  "security": "reality",
                  "sni": "example.org",
                  "flow": "",
                  "allowInsecure": false
                }
              ]
            }
            """
        } else {
            store = """
            {
              "activeId": "srv-awg",
              "preferredId": "srv-awg",
              "servers": [
                {
                  "id": "srv-awg",
                  "name": "Test AWG",
                  "protocol": "amneziawg",
                  "host": "203.0.113.30",
                  "resolvedIps": ["203.0.113.30"],
                  "port": 51820,
                  "transport": "udp",
                  "security": "awg",
                  "awgConfig": {
                    "interface": {
                      "privateKey": "MDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDA=",
                      "addresses": ["10.8.0.2/32"],
                      "dns": ["1.1.1.1"],
                      "mtu": 1280
                    },
                    "peer": {
                      "publicKey": "MTExMTExMTExMTExMTExMTExMTExMTExMTExMTExMTE=",
                      "endpoint": "203.0.113.30:51820",
                      "allowedIPs": ["0.0.0.0/0"]
                    }
                  }
                }
              ]
            }
            """
        }
        try AtomicFile.writeText(store, to: paths.serversFilePath, mode: 0o600)
        try AtomicFile.writeText("0123456789abcdef0123456789abcdef\n", to: paths.apiSecretPath, mode: 0o600)
    }

    private func defaultOnRunner(
        paths: NukeroPaths,
        pfArmed: Bool = true,
        xrayRunning: Bool = true,
        awgRunning: Bool = false,
        singboxRunning: Bool = true,
        utunActive: Bool = true,
        conflictsNetstatV4: String = "Destination Gateway Flags Netif\ndefault 192.168.1.1 UGScg en0\n",
        conflictsScutilProxy: String = "",
        conflictsScutilDns: String = "nameserver[0] : 1.1.1.1\n",
        pfBootResult: CommandOutput = CommandOutput(status: 0, stdout: "", stderr: ""),
        singboxCheckResult: CommandOutput = CommandOutput(status: 0, stdout: "", stderr: ""),
        awgCheckResult: CommandOutput = CommandOutput(status: 0, stdout: "", stderr: "")
    ) -> RecordingCommandRunner {
        let runner = RecordingCommandRunner()
        runner.handler = { path, args, _ in
            let base = (path as NSString).lastPathComponent
            if base == "scutil" && args == ["--dns"] {
                return CommandOutput(status: 0, stdout: conflictsScutilDns)
            }
            if base == "scutil" && args == ["--proxy"] {
                return CommandOutput(status: 0, stdout: conflictsScutilProxy)
            }
            if base == "netstat" && args == ["-rn", "-f", "inet"] {
                return CommandOutput(status: 0, stdout: conflictsNetstatV4)
            }
            if base == "netstat" && args == ["-rn", "-f", "inet6"] {
                return CommandOutput(status: 0, stdout: "Destination Gateway Flags Netif\n")
            }
            if base == "sing-box" || base == "nukero-singbox" {
                return singboxCheckResult
            }
            if base == "nukero-awg" && args.first == "check" {
                return awgCheckResult
            }
            if path == paths.pfBootScriptPath {
                return pfBootResult
            }
            if base == "ifconfig" && args == ["utun99"] {
                if utunActive {
                    return CommandOutput(status: 0, stdout: "utun99: flags=8051<UP,POINTOPOINT,RUNNING>\n\tinet 172.19.0.1 --> 172.19.0.2\n")
                }
                return CommandOutput(status: 1, stdout: "", stderr: "interface utun99 does not exist")
            }
            if base == "ifconfig" && args.isEmpty {
                return CommandOutput(status: 0, stdout: "en0: flags=8863<UP,BROADCAST,SMART,RUNNING>\n\tinet 192.168.1.42 netmask 0xffffff00\n\tstatus: active\n")
            }
            if base == "launchctl" && args.first == "print" {
                let svc = args.dropFirst().first ?? ""
                if svc == "system/com.nukero.xray" && xrayRunning {
                    return CommandOutput(status: 0, stdout: "state = running\npid = 1001\n")
                }
                if svc == "system/com.nukero.awg" && awgRunning {
                    return CommandOutput(status: 0, stdout: "state = running\npid = 1002\n")
                }
                if svc == "system/com.nukero.singbox" && singboxRunning {
                    return CommandOutput(status: 0, stdout: "state = running\npid = 1003\n")
                }
                return CommandOutput(status: 113, stdout: "", stderr: "Could not find service")
            }
            if base == "pgrep" {
                return CommandOutput(status: 1, stdout: "")
            }
            if base == "ps" && args.contains("-p") {
                return CommandOutput(status: 0, stdout: "USER GROUP UID GID\n_nukero_proxy nukero-proxy 489 889\n")
            }
            if base == "pfctl" && args == ["-s", "info"] {
                return CommandOutput(status: 0, stdout: pfArmed ? "Status: Enabled\n" : "Status: Disabled\n")
            }
            if base == "pfctl" && args == ["-a", "nukero", "-s", "rules", "-v"] {
                return CommandOutput(status: 0, stdout: pfArmed ? "block return out quick all\n" : "")
            }
            if base == "networksetup" && args == ["-listnetworkserviceorder"] {
                return CommandOutput(status: 0, stdout: "(1) Wi-Fi\n(Hardware Port: Wi-Fi, Device: en0)\n")
            }
            if base == "networksetup" && args.first == "-getdnsservers" {
                return CommandOutput(status: 0, stdout: "There aren't any DNS Servers set on Wi-Fi.\n")
            }
            return CommandOutput(status: 0, stdout: "", stderr: "")
        }
        return runner
    }

    // MARK: - `nukero off` (ported from test_off_exit_status.py)

    private func runOffHelper(
        parallel: Bool = false,
        anchorUnreadable: Bool = false,
        pfBootResult: CommandOutput = CommandOutput(status: 0, stdout: ""),
        anchorStillArmed: Bool = false,
        singboxRunning: Bool = false,
        xrayRunning: Bool = false,
        awgRunning: Bool = false,
        bootoutTimedOut: Bool = false,
        pkillTimedOut: Bool = false,
        dnsBackupUnwritable: Bool = false
    ) throws -> (output: LifecycleOutput, paths: NukeroPaths, runner: RecordingCommandRunner) {
        let dir = try makeTempDir()
        let paths = NukeroPaths.under(root: dir.path)
        try DesiredState.write(.on, paths: paths)
        try AtomicFile.writeText("1999999999\n", to: paths.pauseUntilFile, mode: 0o644)

        let runner = RecordingCommandRunner()
        runner.allowsConcurrentCommands = parallel
        runner.handler = { path, args, _ in
            let base = (path as NSString).lastPathComponent
            if path == paths.pfBootScriptPath && args == ["off"] {
                return pfBootResult
            }
            if base == "launchctl" && args.first == "bootout" {
                return bootoutTimedOut ? CommandOutput(status: 124, stdout: "", stderr: "", timedOut: true) : CommandOutput(status: 0, stdout: "")
            }
            if base == "pkill" {
                return pkillTimedOut ? CommandOutput(status: 124, stdout: "", stderr: "", timedOut: true) : CommandOutput(status: 0, stdout: "")
            }
            if base == "pfctl" && args == ["-s", "info"] {
                return CommandOutput(status: 0, stdout: anchorStillArmed ? "Status: Enabled\n" : "Status: Disabled\n")
            }
            if base == "pfctl" && args.starts(with: ["-a", "nukero", "-s", "rules"]) {
                if anchorUnreadable { return CommandOutput(status: 124, stdout: "", timedOut: true) }
                return CommandOutput(status: 0, stdout: anchorStillArmed ? "block return out quick all\n" : "")
            }
            if base == "launchctl" && args.first == "print" {
                let svc = args.dropFirst().first ?? ""
                if svc == "system/com.nukero.singbox" && singboxRunning {
                    return CommandOutput(status: 0, stdout: "state = running\npid = 4242\n")
                }
                if svc == "system/com.nukero.xray" && xrayRunning {
                    return CommandOutput(status: 0, stdout: "state = running\npid = 4241\n")
                }
                if svc == "system/com.nukero.awg" && awgRunning {
                    return CommandOutput(status: 0, stdout: "state = running\npid = 4243\n")
                }
                return CommandOutput(status: 113, stdout: "")
            }
            if base == "pgrep" {
                return CommandOutput(status: 1, stdout: "")
            }
            if base == "networksetup" && args == ["-listnetworkserviceorder"] {
                return dnsBackupUnwritable ? CommandOutput(status: 1, stdout: "") : CommandOutput(status: 0, stdout: "(1) Wi-Fi\n(Hardware Port: Wi-Fi, Device: en0)\n")
            }
            if base == "networksetup" && args.first == "-getdnsservers" {
                return CommandOutput(status: 0, stdout: "1.1.1.1\n")
            }
            return CommandOutput(status: 0, stdout: "")
        }

        let out = LifecycleController.turnOff(
            paths: paths,
            runner: runner,
            isRoot: true,
            sleepFn: { _ in }
        )
        return (out, paths, runner)
    }

    func testShutdownBothStrategiesCheckAnchorAndTimeout() throws {
        for parallel in [false, true] {
            XCTAssertEqual(try runOffHelper(parallel: parallel).output.exitCode, 0)
            XCTAssertNotEqual(try runOffHelper(parallel: parallel, anchorStillArmed: true).output.exitCode, 0)
            XCTAssertNotEqual(try runOffHelper(parallel: parallel, anchorUnreadable: true).output.exitCode, 0)
            let calls = try runOffHelper(parallel: parallel, bootoutTimedOut: true).runner.calls
            let lastStop = try XCTUnwrap(calls.lastIndex { $0.args.first == "bootout" })
            let firstKill = try XCTUnwrap(calls.firstIndex { $0.path.hasSuffix("/pkill") })
            XCTAssertLessThan(lastStop, firstKill)
        }
    }

    func testCleanOffSucceeds() throws {
        let (out, paths, _) = try runOffHelper()
        XCTAssertEqual(out.exitCode, 0)
        XCTAssertEqual(DesiredState.read(paths: paths), .off)
        XCTAssertFalse(PauseStateStore.isCaptivePauseActive(paths: paths))
        XCTAssertTrue(out.stdout.contains("Direct internet access restored"))
    }

    func testOffFailsWhenDNSCannotBeVerified() throws {
        let (out, _, _) = try runOffHelper(dnsBackupUnwritable: true)
        XCTAssertNotEqual(out.exitCode, 0)
        XCTAssertFalse(out.stdout.contains("Direct internet access restored"))
        XCTAssertTrue(out.stderr.contains("DNS"))
    }

    func testOffRequiresRoot() throws {
        let dir = try makeTempDir()
        let out = LifecycleController.turnOff(paths: NukeroPaths.under(root: dir.path), isRoot: false)
        XCTAssertEqual(out.exitCode, 1)
        XCTAssertTrue(out.stderr.contains("requires root"))
    }

    func testOffPfBootFailureIsReported() throws {
        let (out, _, _) = try runOffHelper(
            pfBootResult: CommandOutput(status: 1, stdout: "", stderr: "pfctl: lock busy"),
            anchorStillArmed: true
        )
        XCTAssertEqual(out.exitCode, 1)
        XCTAssertFalse(out.stdout.contains("Direct internet access restored"))
        let errLines = out.stderr.components(separatedBy: .newlines).filter { $0.hasPrefix("[!]") }
        XCTAssertFalse(errLines.isEmpty)
        let shown = errLines.last ?? ""
        XCTAssertTrue(shown.contains("not fully disabled"))
        XCTAssertTrue(shown.contains("PF disarm failed"))
    }

    func testOffPfBootTimeoutDoesNotCrashAndRecordsIntent() throws {
        let (out, paths, _) = try runOffHelper(
            pfBootResult: CommandOutput(status: 124, stdout: "", stderr: "", timedOut: true),
            anchorStillArmed: true
        )
        XCTAssertEqual(out.exitCode, 1)
        XCTAssertEqual(DesiredState.read(paths: paths), .off)
        XCTAssertFalse(out.stdout.contains("Direct internet access restored"))
    }

    func testOffAnchorStillArmedIsFailure() throws {
        let (out, _, _) = try runOffHelper(anchorStillArmed: true)
        XCTAssertEqual(out.exitCode, 1)
        XCTAssertTrue(out.stderr.lowercased().contains("kill-switch"))
    }

    func testOffSingboxStillRunningIsFailure() throws {
        let (out, _, _) = try runOffHelper(singboxRunning: true)
        XCTAssertEqual(out.exitCode, 1)
        XCTAssertTrue(out.stderr.contains("nukero-singbox"))
    }

    func testOffAwgStillRunningIsFailure() throws {
        let (out, _, _) = try runOffHelper(awgRunning: true)
        XCTAssertEqual(out.exitCode, 1)
        XCTAssertTrue(out.stderr.contains("nukero-awg"))
    }

    func testOffPkillAndBootoutTimeoutsDoNotCrash() throws {
        let (out, _, _) = try runOffHelper(bootoutTimedOut: true, pkillTimedOut: true)
        XCTAssertEqual(out.exitCode, 0)
        XCTAssertTrue(out.stdout.contains("Direct internet access restored"))
    }

    // MARK: - `nukero on [--force]`

    func testOnRequiresRoot() throws {
        let dir = try makeTempDir()
        let out = LifecycleController.turnOn(paths: NukeroPaths.under(root: dir.path), isRoot: false)
        XCTAssertEqual(out.exitCode, 1)
        XCTAssertTrue(out.stderr.contains("requires root"))
    }

    func testOnRejectsConflictsWithoutForceAndAllowsWithForce() throws {
        let dir = try makeTempDir()
        let paths = NukeroPaths.under(root: dir.path)
        try writeSampleStore(paths: paths)
        let runner = defaultOnRunner(
            paths: paths,
            conflictsNetstatV4: "Destination Gateway Flags Netif\n0.0.0.0/1 link#12 UCS utun3\n",
            conflictsScutilProxy: "HTTPEnable : 1\nHTTPProxy : 127.0.0.1\nHTTPPort : 10809\n",
            conflictsScutilDns: "nameserver[0] : 198.18.0.2\n"
        )
        let prober = StubProber()

        let blocked = LifecycleController.turnOn(
            force: false,
            paths: paths,
            runner: runner,
            prober: prober,
            isRoot: true,
            portChecker: { _, _, _ in true },
            sleepFn: { _ in }
        )
        XCTAssertEqual(blocked.exitCode, 1)
        XCTAssertTrue(blocked.stderr.contains("Conflict detected"))
        XCTAssertTrue(blocked.stderr.contains("utun3"))
        XCTAssertTrue(blocked.stderr.contains("198.18.0.2"))
        XCTAssertTrue(blocked.stderr.contains("HTTP 127.0.0.1:10809"))

        let forced = LifecycleController.turnOn(
            force: true,
            paths: paths,
            runner: runner,
            prober: prober,
            isRoot: true,
            portChecker: { _, _, _ in true },
            sleepFn: { _ in }
        )
        XCTAssertEqual(forced.exitCode, 0, forced.stderr)
        XCTAssertEqual(DesiredState.read(paths: paths), .on)
    }

    func testOnOrderingDesiredStateBeforePfBootAndKillStatesBeforeDaemons() throws {
        let dir = try makeTempDir()
        let paths = NukeroPaths.under(root: dir.path)
        try writeSampleStore(paths: paths)
        try DesiredState.write(.off, paths: paths)
        try AtomicFile.writeText("1999999999\n", to: paths.pauseUntilFile, mode: 0o644)

        var desiredStateAtPfBoot: DesiredState.Value?
        let runner = defaultOnRunner(paths: paths)
        let baseHandler = runner.handler
        runner.handler = { path, args, timeout in
            if path == paths.pfBootScriptPath && args == ["on", "--no-dns-sync"] {
                desiredStateAtPfBoot = DesiredState.read(paths: paths)
            }
            return baseHandler?(path, args, timeout) ?? CommandOutput(status: 0, stdout: "")
        }

        let out = LifecycleController.turnOn(
            force: false,
            paths: paths,
            runner: runner,
            prober: StubProber(),
            isRoot: true,
            portChecker: { _, _, _ in true },
            sleepFn: { _ in }
        )
        XCTAssertEqual(out.exitCode, 0, out.stderr)
        XCTAssertEqual(desiredStateAtPfBoot, .on, "desired_state=on must be persisted before nukero-pf-boot.sh on")
        XCTAssertFalse(PauseStateStore.isCaptivePauseActive(paths: paths))
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.singboxConfPath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.pfEgressFile))
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.activeServerMetaPath))

        // Verify ordering: pf-boot on --no-dns-sync -> pfctl -k (kill states) -> launchctl enable/start xray -> sing-box
        let pfBootIdx = runner.calls.firstIndex { $0.path == paths.pfBootScriptPath && $0.args == ["on", "--no-dns-sync"] }
        let killStatesIdx = runner.calls.firstIndex { $0.path == PFControl.pfctl && $0.args.first == "-k" }
        let stopOtherIdx = runner.calls.firstIndex { $0.args == ["disable", "system/com.nukero.awg"] }
        let startXrayIdx = runner.calls.firstIndex { $0.args == ["enable", "system/com.nukero.xray"] }
        let startSingboxIdx = runner.calls.firstIndex { $0.args == ["enable", "system/com.nukero.singbox"] }

        XCTAssertNotNil(pfBootIdx)
        XCTAssertNotNil(killStatesIdx)
        XCTAssertNotNil(stopOtherIdx)
        XCTAssertNotNil(startXrayIdx)
        XCTAssertNotNil(startSingboxIdx)
        if let pfBootIdx, let killStatesIdx, let startXrayIdx, let startSingboxIdx {
            XCTAssertLessThan(pfBootIdx, killStatesIdx)
            XCTAssertLessThan(killStatesIdx, startXrayIdx)
            XCTAssertLessThan(startXrayIdx, startSingboxIdx)
        }
    }

    func testOnSingboxCheckFailureAbortsBeforeDesiredStateOrPfBoot() throws {
        let dir = try makeTempDir()
        let paths = NukeroPaths.under(root: dir.path)
        try writeSampleStore(paths: paths)
        try DesiredState.write(.off, paths: paths)

        let runner = defaultOnRunner(
            paths: paths,
            singboxCheckResult: CommandOutput(status: 1, stdout: "", stderr: "invalid config")
        )
        let out = LifecycleController.turnOn(
            paths: paths,
            runner: runner,
            prober: StubProber(),
            isRoot: true,
            portChecker: { _, _, _ in true },
            sleepFn: { _ in }
        )
        XCTAssertEqual(out.exitCode, 1)
        XCTAssertTrue(out.stderr.contains("sing-box config check failed"))
        XCTAssertEqual(DesiredState.read(paths: paths), .off)
        XCTAssertFalse(runner.calls.contains { $0.path == paths.pfBootScriptPath })
    }

    func testOnAwgEngineSyncsAwgConfigAndDisablesXray() throws {
        let dir = try makeTempDir()
        let paths = NukeroPaths.under(root: dir.path)
        try writeSampleStore(paths: paths, engine: .amneziaWG)
        try AtomicFile.writeText("#!/bin/sh\nexit 0\n", to: paths.awgBin, mode: 0o755)

        let runner = defaultOnRunner(paths: paths, xrayRunning: false, awgRunning: true)
        let out = LifecycleController.turnOn(
            paths: paths,
            runner: runner,
            prober: StubProber(),
            isRoot: true,
            portChecker: { _, _, _ in true },
            sleepFn: { _ in }
        )
        XCTAssertEqual(out.exitCode, 0, out.stderr)
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.awgConfPath))
        XCTAssertTrue(runner.calls.contains { $0.args == ["disable", "system/com.nukero.xray"] })
        XCTAssertTrue(runner.calls.contains { $0.args == ["enable", "system/com.nukero.awg"] })
    }

    func testOnDaemonFailureReturns1WhileKeepingPfArmed() throws {
        let dir = try makeTempDir()
        let paths = NukeroPaths.under(root: dir.path)
        try writeSampleStore(paths: paths)
        let runner = defaultOnRunner(paths: paths, utunActive: false)

        let out = LifecycleController.turnOn(
            paths: paths,
            runner: runner,
            prober: StubProber(),
            isRoot: true,
            portChecker: { _, _, _ in true },
            sleepFn: { _ in }
        )
        XCTAssertEqual(out.exitCode, 1)
        XCTAssertTrue(out.stderr.contains("PF Kill-Switch is active, but one or more tunnel daemons failed to start"))
    }

    // MARK: - `nukero dns-sync`

    func testDnsSyncRequiresRoot() throws {
        let dir = try makeTempDir()
        let out = LifecycleController.dnsSync(paths: NukeroPaths.under(root: dir.path), isRoot: false)
        XCTAssertEqual(out.exitCode, 1)
        let parsed = try JSONValue.parse(string: out.stderr)
        XCTAssertEqual(parsed["status"], .string("error"))
    }

    func testDnsSyncSkipsWhenProtectionNotActive() throws {
        let dir = try makeTempDir()
        let paths = NukeroPaths.under(root: dir.path)
        try DesiredState.write(.off, paths: paths)
        let runner = defaultOnRunner(paths: paths, pfArmed: false, singboxRunning: false)

        let out = LifecycleController.dnsSync(paths: paths, runner: runner, isRoot: true)
        XCTAssertEqual(out.exitCode, 0)
        let parsed = try JSONValue.parse(string: out.stdout)
        XCTAssertEqual(parsed["status"], .string("skipped"))
        XCTAssertEqual(parsed["message"], .string("Protection is not active"))
    }

    func testDNSFailurePreventsSuccessForEnableSyncAndPause() throws {
        let dir = try makeTempDir()
        let paths = NukeroPaths.under(root: dir.path)
        try writeSampleStore(paths: paths)
        try DesiredState.write(.on, paths: paths)
        let runner = defaultOnRunner(paths: paths)
        let normal = runner.handler
        runner.handler = { path, args, timeout in
            if args.first == "-getdnsservers" { return CommandOutput(status: 1, stdout: "") }
            if args == ["print", "system/com.nukero.netwatch"] {
                return CommandOutput(status: 0, stdout: "state = running\npid = 555\n")
            }
            return normal?(path, args, timeout) ?? CommandOutput(status: 1, stdout: "")
        }
        let on = LifecycleController.turnOn(force: true, paths: paths, runner: runner,
            prober: StubProber(), isRoot: true, portChecker: { _, _, _ in true }, sleepFn: { _ in })
        XCTAssertNotEqual(on.exitCode, 0)
        XCTAssertTrue(on.stderr.contains("DNS"))
        XCTAssertNotEqual(LifecycleController.dnsSync(paths: paths, runner: runner, isRoot: true).exitCode, 0)
        let pause = LifecycleController.pause(seconds: 300, paths: paths, runner: runner,
            prober: StubProber(), isRoot: true, portChecker: { _, _, _ in true }, sleepFn: { _ in })
        XCTAssertNotEqual(pause.exitCode, 0)
        XCTAssertTrue(pause.stderr.contains("DNS"))
        XCTAssertFalse(PauseStateStore.isCaptivePauseActive(paths: paths))
    }

    func testDnsSyncSucceedsWhenProtectionActive() throws {
        let dir = try makeTempDir()
        let paths = NukeroPaths.under(root: dir.path)
        try DesiredState.write(.on, paths: paths)
        let runner = defaultOnRunner(paths: paths, pfArmed: true, singboxRunning: true)

        let out = LifecycleController.dnsSync(paths: paths, runner: runner, isRoot: true)
        XCTAssertEqual(out.exitCode, 0)
        let parsed = try JSONValue.parse(string: out.stdout)
        XCTAssertEqual(parsed["status"], .string("ok"))
        XCTAssertTrue((parsed["message"]?.stringValue ?? "").contains("Synced DNS"))
    }

    // MARK: - `nukero resume-if-expired`

    func testResumeIfExpiredNoopWhenNoPause() throws {
        let dir = try makeTempDir()
        let paths = NukeroPaths.under(root: dir.path)
        let out = LifecycleController.resumeIfExpired(
            paths: paths,
            runner: RecordingCommandRunner(),
            isRoot: true,
            nowProvider: { 1_700_000_000 }
        )
        XCTAssertEqual(out.exitCode, 0)
        let parsed = try JSONValue.parse(string: out.stdout)
        XCTAssertEqual(parsed["status"], .string("noop"))
        XCTAssertEqual(parsed["reason"], .string("no_pause"))
    }

    func testResumeIfExpiredWaitingWhenNotYetExpired() throws {
        let dir = try makeTempDir()
        let paths = NukeroPaths.under(root: dir.path)
        try AtomicFile.writeText("1700000300\n", to: paths.pauseUntilFile, mode: 0o644)

        let out = LifecycleController.resumeIfExpired(
            paths: paths,
            runner: RecordingCommandRunner(),
            isRoot: true,
            nowProvider: { 1_700_000_120 }
        )
        XCTAssertEqual(out.exitCode, 0)
        let parsed = try JSONValue.parse(string: out.stdout)
        XCTAssertEqual(parsed["status"], .string("waiting"))
        XCTAssertEqual(parsed["pauseUntil"], .int(1_700_000_300))
        XCTAssertEqual(parsed["remaining"], .int(180))
    }

    func testResumeIfExpiredRearmsAndNotifiesWhenExpired() throws {
        let dir = try makeTempDir()
        let paths = NukeroPaths.under(root: dir.path)
        try writeSampleStore(paths: paths)
        try AtomicFile.writeText("1700000000\n", to: paths.pauseUntilFile, mode: 0o644)
        let runner = defaultOnRunner(paths: paths)

        let out = LifecycleController.resumeIfExpired(
            paths: paths,
            runner: runner,
            prober: StubProber(),
            isRoot: true,
            portChecker: { _, _, _ in true },
            nowProvider: { 1_700_000_010 },
            sleepFn: { _ in }
        )
        XCTAssertEqual(out.exitCode, 0, out.stderr)
        XCTAssertFalse(PauseStateStore.isCaptivePauseActive(paths: paths))
        XCTAssertEqual(DesiredState.read(paths: paths), .on)
        XCTAssertTrue(runner.calls.contains { $0.path == "/usr/bin/osascript" })
    }

    // MARK: - IPv6-only uplink detection (ported from test_ipv6_only_network.py)

    func testIPv6OnlyNetworkDetectionMatrix() {
        let v4Header = "Routing tables\n\nInternet:\nDestination Gateway Flags Netif Expire\n"
        let v6Header = "Routing tables\n\nInternet6:\nDestination Gateway Flags Netif Expire\n"
        let v4Physical = v4Header + "default 192.168.1.1 UGScg en0\n"
        let v4TunnelOnly = v4Header + "0/1 172.19.0.1 UGScg utun99\n"
        let v6Physical = v6Header + "default fe80::1%en0 UGcg en0\n"
        let v6None = v6Header + "::1 ::1 UHL lo0\n"

        func check(v4: String, v6: String, fail: Bool = false) -> [String] {
            let r = RecordingCommandRunner()
            r.handler = { _, args, _ in
                if fail { return CommandOutput(status: 1, stdout: "", stderr: "boom") }
                return CommandOutput(status: 0, stdout: args.last == "inet" ? v4 : v6)
            }
            return NetworkConflicts.detectIPv6OnlyNetwork(runner: r)
        }

        XCTAssertEqual(check(v4: v4TunnelOnly, v6: v6Physical), [NetworkConflicts.ipv6OnlyNetworkWarning])
        XCTAssertEqual(check(v4: v4Physical, v6: v6Physical), [])
        XCTAssertEqual(check(v4: v4Physical, v6: v6None), [])
        XCTAssertEqual(check(v4: v4TunnelOnly, v6: v6None), [])
        XCTAssertEqual(check(v4: v4TunnelOnly, v6: v6Physical, fail: true), [])
    }

    // MARK: - `nukero pause` & `pause-watcher` (ADR 0002)

    func testPauseValidatesRootAndDuration() throws {
        let dir = try makeTempDir()
        let paths = NukeroPaths.under(root: dir.path)

        let nonRoot = LifecycleController.pause(seconds: 300, paths: paths, isRoot: false)
        XCTAssertEqual(nonRoot.exitCode, 1)
        XCTAssertEqual(try JSONValue.parse(string: nonRoot.stderr)["status"], .string("error"))

        let tooShort = LifecycleController.pause(seconds: 30, paths: paths, isRoot: true)
        XCTAssertEqual(tooShort.exitCode, 1)

        let tooLong = LifecycleController.pause(seconds: 7200, paths: paths, isRoot: true)
        XCTAssertEqual(tooLong.exitCode, 1)
    }

    func testPauseFailsClosedWhenNetwatchUnavailable() throws {
        let dir = try makeTempDir()
        let paths = NukeroPaths.under(root: dir.path)
        let runner = RecordingCommandRunner()
        runner.handler = { path, args, _ in
            let base = (path as NSString).lastPathComponent
            if base == "launchctl" && args.first == "print" {
                return CommandOutput(status: 113, stdout: "")
            }
            if base == "pgrep" {
                return CommandOutput(status: 1, stdout: "")
            }
            return CommandOutput(status: 0, stdout: "")
        }

        let out = LifecycleController.pause(
            seconds: 300,
            paths: paths,
            runner: runner,
            isRoot: true,
            nowProvider: { 1_700_000_000 },
            sleepFn: { _ in }
        )
        XCTAssertEqual(out.exitCode, 1)
        XCTAssertTrue(out.stderr.contains("nukero-netwatch"))
        XCTAssertFalse(runner.calls.contains { $0.path == paths.pfBootScriptPath && $0.args == ["captive"] })
        XCTAssertFalse(PauseStateStore.isCaptivePauseActive(paths: paths))
    }

    func testPauseSucceedsWithoutCreatingPidFileAndCleansStalePidFile() throws {
        let dir = try makeTempDir()
        let paths = NukeroPaths.under(root: dir.path)
        try AtomicFile.writeText("99999\n", to: paths.pauseWatcherPidFile, mode: 0o644)

        let runner = RecordingCommandRunner()
        runner.handler = { path, args, _ in
            let base = (path as NSString).lastPathComponent
            if base == "launchctl" && args == ["print", "system/com.nukero.netwatch"] {
                return CommandOutput(status: 0, stdout: "state = running\npid = 555\n")
            }
            if base == "networksetup" && args == ["-listnetworkserviceorder"] {
                return CommandOutput(status: 0, stdout: "(1) Wi-Fi\n(Hardware Port: Wi-Fi, Device: en0)\n")
            }
            if base == "networksetup" && args.first == "-getdnsservers" {
                return CommandOutput(status: 0, stdout: "1.1.1.1\n")
            }
            return CommandOutput(status: 0, stdout: "")
        }

        let out = LifecycleController.pause(
            seconds: 300,
            paths: paths,
            runner: runner,
            isRoot: true,
            nowProvider: { 1_700_000_000 },
            sleepFn: { _ in }
        )
        XCTAssertEqual(out.exitCode, 0, out.stderr)
        let parsed = try JSONValue.parse(string: out.stdout)
        XCTAssertEqual(parsed["status"], .string("ok"))
        XCTAssertEqual(parsed["pauseUntil"], .int(1_700_000_300))
        XCTAssertEqual(parsed["seconds"], .int(300))
        XCTAssertEqual(parsed["watcherPid"], .int(555))
        XCTAssertEqual(PauseStateStore.readPauseUntil(paths: paths), 1_700_000_300)
        XCTAssertNotNil(PauseStateStore.readPauseToken(paths: paths))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.pauseWatcherPidFile))
        XCTAssertTrue(runner.calls.contains { $0.path == paths.pfBootScriptPath && $0.args == ["captive"] })
    }

    func testPauseRollsBackIfNetwatchDiesDuringSetup() throws {
        let dir = try makeTempDir()
        let paths = NukeroPaths.under(root: dir.path)
        try writeSampleStore(paths: paths)
        var netwatchChecks = 0
        let runner = defaultOnRunner(paths: paths)
        let baseHandler = runner.handler
        runner.handler = { path, args, timeout in
            let base = (path as NSString).lastPathComponent
            if base == "launchctl" && args == ["print", "system/com.nukero.netwatch"] {
                netwatchChecks += 1
                // Alive on pre-check, dead on post-check
                return netwatchChecks == 1
                    ? CommandOutput(status: 0, stdout: "state = running\npid = 555\n")
                    : CommandOutput(status: 113, stdout: "")
            }
            return baseHandler?(path, args, timeout) ?? CommandOutput(status: 0, stdout: "")
        }

        let out = LifecycleController.pause(
            seconds: 300,
            paths: paths,
            runner: runner,
            prober: StubProber(),
            isRoot: true,
            portChecker: { _, _, _ in true },
            nowProvider: { 1_700_000_000 },
            sleepFn: { _ in }
        )
        XCTAssertEqual(out.exitCode, 1)
        XCTAssertTrue(out.stderr.contains("protection restored"))
        XCTAssertFalse(PauseStateStore.isCaptivePauseActive(paths: paths))
        XCTAssertEqual(DesiredState.read(paths: paths), .on)
    }

    /// `pause_until` alone stops both the pause watcher (it needs the token) and the kill-switch guard,
    /// so a half-written pause must be undone instead of leaving the open captive profile loaded.
    func testPauseRollsBackWhenPauseFilesCannotBeWritten() throws {
        let dir = try makeTempDir()
        let paths = NukeroPaths.under(root: dir.path)
        try writeSampleStore(paths: paths)
        // A directory in place of the token file makes its atomic rename fail after `pause_until` is written.
        try FileManager.default.createDirectory(atPath: paths.pauseTokenFile, withIntermediateDirectories: true)
        let runner = defaultOnRunner(paths: paths)
        let baseHandler = runner.handler
        runner.handler = { path, args, timeout in
            if (path as NSString).lastPathComponent == "launchctl" && args == ["print", "system/com.nukero.netwatch"] {
                return CommandOutput(status: 0, stdout: "state = running\npid = 555\n")
            }
            return baseHandler?(path, args, timeout) ?? CommandOutput(status: 0, stdout: "")
        }

        let out = LifecycleController.pause(
            seconds: 300,
            paths: paths,
            runner: runner,
            prober: StubProber(),
            isRoot: true,
            portChecker: { _, _, _ in true },
            nowProvider: { 1_700_000_000 },
            sleepFn: { _ in }
        )
        XCTAssertEqual(out.exitCode, 1)
        XCTAssertTrue(out.stderr.contains("protection restored"), out.stderr)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.pauseUntilFile))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.pauseTokenFile))
        let pfCalls = runner.calls.filter { $0.path == paths.pfBootScriptPath }.map { $0.args.first ?? "" }
        XCTAssertEqual(pfCalls, ["captive", "on"])
    }

    func testPauseWatcherNoopReturnsZero() {
        let out = LifecycleController.pauseWatcherNoop()
        XCTAssertEqual(out.exitCode, 0)
    }

    // MARK: - Kill-switch self-heal

    /// A scripted kernel: `pf-boot on` arms PF unless `bootFails`; `armedAfterBoot` lets it lie.
    private func makeKillSwitchRunner(paths: NukeroPaths, armed: Bool, bootFails: Bool = false,
                                      armedAfterBoot: Bool = true) -> RecordingCommandRunner {
        let runner = RecordingCommandRunner()
        var isArmed = armed
        runner.handler = { path, args, _ in
            let base = (path as NSString).lastPathComponent
            if path == paths.pfBootScriptPath {
                if bootFails { return CommandOutput(status: 1, stdout: "", stderr: "pfctl: DIOCSTART failed") }
                isArmed = armedAfterBoot
                return CommandOutput(status: 0, stdout: "")
            }
            if base == "pfctl" && args == ["-s", "info"] {
                return CommandOutput(status: 0, stdout: isArmed ? "Status: Enabled\n" : "Status: Disabled\n")
            }
            if base == "pfctl" && args == ["-sr"] {
                return CommandOutput(status: 0, stdout: "anchor \"nukero\" all\nanchor \"com.apple/*\" all\n")
            }
            if base == "pfctl" && args == ["-a", "nukero", "-s", "rules"] {
                return CommandOutput(status: 0, stdout: "block return out quick all\n")
            }
            if base == "ifconfig" {
                return CommandOutput(status: 0, stdout: "en0: flags=8863<UP>\n\tinet 192.168.1.20 netmask 0xffffff00\n")
            }
            return CommandOutput(status: 0, stdout: "")
        }
        return runner
    }

    private func bootCalls(_ runner: RecordingCommandRunner, _ paths: NukeroPaths) -> [[String]] {
        runner.calls.filter { $0.path == paths.pfBootScriptPath }.map(\.args)
    }

    func testEnsureKillSwitchRearmsDisabledPFAndKillsStaleStates() throws {
        let paths = NukeroPaths.under(root: try makeTempDir().path)
        try DesiredState.write(.on, paths: paths)
        let runner = makeKillSwitchRunner(paths: paths, armed: false)

        XCTAssertEqual(LifecycleController.ensureKillSwitchArmed(paths: paths, runner: runner), .rearmed([.pfDisabled]))
        XCTAssertEqual(bootCalls(runner, paths), [["on", "--no-dns-sync"]])
        let bootIndex = try XCTUnwrap(runner.calls.firstIndex { $0.path == paths.pfBootScriptPath })
        let killIndex = try XCTUnwrap(runner.calls.firstIndex { $0.args == ["-k", "192.168.1.20"] })
        XCTAssertLessThan(bootIndex, killIndex, "stale direct states are killed only after PF is armed again")
    }

    func testEnsureKillSwitchLeavesArmedPFAlone() throws {
        let paths = NukeroPaths.under(root: try makeTempDir().path)
        try DesiredState.write(.on, paths: paths)
        let runner = makeKillSwitchRunner(paths: paths, armed: true)
        XCTAssertEqual(LifecycleController.ensureKillSwitchArmed(paths: paths, runner: runner), .armed)
        XCTAssertTrue(bootCalls(runner, paths).isEmpty)
    }

    func testEnsureKillSwitchNeverArmsWhenProtectionIsNotWanted() throws {
        // off, a missing desired_state (never a wish), an active and an expired captive pause
        for setup in ["off", "missing", "pause_until", "pause_token"] {
            let paths = NukeroPaths.under(root: try makeTempDir().path)
            switch setup {
            case "off": try DesiredState.write(.off, paths: paths)
            case "missing": break
            case "pause_until":
                try DesiredState.write(.on, paths: paths)
                try AtomicFile.writeText("1\n", to: paths.pauseUntilFile, mode: 0o644)
            default:
                try DesiredState.write(.on, paths: paths)
                try AtomicFile.writeText("abc\n", to: paths.pauseTokenFile, mode: 0o600)
            }
            let runner = makeKillSwitchRunner(paths: paths, armed: false)
            XCTAssertEqual(LifecycleController.ensureKillSwitchArmed(paths: paths, runner: runner), .notWanted, setup)
            XCTAssertTrue(runner.calls.isEmpty, "\(setup): not even pfctl is read")
        }
    }

    func testEnsureKillSwitchReportsFailedAndUnverifiedRearm() throws {
        let paths = NukeroPaths.under(root: try makeTempDir().path)
        try DesiredState.write(.on, paths: paths)
        let failing = makeKillSwitchRunner(paths: paths, armed: false, bootFails: true)
        XCTAssertEqual(LifecycleController.ensureKillSwitchArmed(paths: paths, runner: failing), .failed("pfctl: DIOCSTART failed"))
        XCTAssertFalse(failing.calls.contains { $0.args.first == "-k" }, "no state flush without an armed kill-switch")

        let lying = makeKillSwitchRunner(paths: paths, armed: false, armedAfterBoot: false)
        XCTAssertEqual(LifecycleController.ensureKillSwitchArmed(paths: paths, runner: lying),
                       .failed("still missing after re-arm: pf-disabled"))
    }
}
