import BypassProbeCore
import CoreRuntime
import Foundation
import LifecycleCore
import RoutingCore
import ServerCore
import StateCore
import SysNetCore
import VPNGuardSchema
import XCTest

private final class RecordingCommandRunner: CommandRunner, @unchecked Sendable {
    struct Call: Equatable {
        let path: String
        let args: [String]
        let timeout: TimeInterval
    }

    var calls: [Call] = []
    var handler: ((String, [String], TimeInterval) -> CommandOutput)?

    func run(_ path: String, _ args: [String], timeout: TimeInterval) -> CommandOutput {
        calls.append(Call(path: path, args: args, timeout: timeout))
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

    func physicalDefaultInterface() -> String? {
        iface
    }
}

final class LifecycleCoreTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vpnguard-lifecycle-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    private func writeSampleStore(paths: VPNGuardPaths, engine: UpstreamEngineKind = .xray) throws {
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
        paths: VPNGuardPaths,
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
            if base == "sing-box" || base == "vpnguard-singbox" {
                return singboxCheckResult
            }
            if base == "vpnguard-awg" && args.first == "check" {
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
                if svc == "system/com.vpnguard.xray" && xrayRunning {
                    return CommandOutput(status: 0, stdout: "state = running\npid = 1001\n")
                }
                if svc == "system/com.vpnguard.awg" && awgRunning {
                    return CommandOutput(status: 0, stdout: "state = running\npid = 1002\n")
                }
                if svc == "system/com.vpnguard.singbox" && singboxRunning {
                    return CommandOutput(status: 0, stdout: "state = running\npid = 1003\n")
                }
                return CommandOutput(status: 113, stdout: "", stderr: "Could not find service")
            }
            if base == "pgrep" {
                return CommandOutput(status: 1, stdout: "")
            }
            if base == "ps" && args.contains("-p") {
                return CommandOutput(status: 0, stdout: "USER GROUP UID GID\n_vpnguard_proxy vpnguard-proxy 489 889\n")
            }
            if base == "pfctl" && args == ["-s", "info"] {
                return CommandOutput(status: 0, stdout: pfArmed ? "Status: Enabled\n" : "Status: Disabled\n")
            }
            if base == "pfctl" && args == ["-a", "vpnguard", "-s", "rules", "-v"] {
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

    // MARK: - `vpnguard off` (ported from test_off_exit_status.py)

    private func runOffHelper(
        pfBootResult: CommandOutput = CommandOutput(status: 0, stdout: ""),
        anchorStillArmed: Bool = false,
        singboxRunning: Bool = false,
        xrayRunning: Bool = false,
        awgRunning: Bool = false,
        bootoutTimedOut: Bool = false,
        pkillTimedOut: Bool = false,
        dnsBackupUnwritable: Bool = false
    ) throws -> (output: LifecycleOutput, paths: VPNGuardPaths, runner: RecordingCommandRunner) {
        let dir = try makeTempDir()
        let paths = VPNGuardPaths.under(root: dir.path)
        try DesiredState.write(.on, paths: paths)
        try AtomicFile.writeText("1999999999\n", to: paths.pauseUntilFile, mode: 0o644)

        let runner = RecordingCommandRunner()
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
            if base == "pfctl" && args == ["-a", "vpnguard", "-s", "rules", "-v"] {
                return CommandOutput(status: 0, stdout: anchorStillArmed ? "block return out quick all\n" : "")
            }
            if base == "launchctl" && args.first == "print" {
                let svc = args.dropFirst().first ?? ""
                if svc == "system/com.vpnguard.singbox" && singboxRunning {
                    return CommandOutput(status: 0, stdout: "state = running\npid = 4242\n")
                }
                if svc == "system/com.vpnguard.xray" && xrayRunning {
                    return CommandOutput(status: 0, stdout: "state = running\npid = 4241\n")
                }
                if svc == "system/com.vpnguard.awg" && awgRunning {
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

    func testCleanOffSucceeds() throws {
        let (out, paths, _) = try runOffHelper()
        XCTAssertEqual(out.exitCode, 0)
        XCTAssertEqual(DesiredState.read(paths: paths), .off)
        XCTAssertFalse(PauseStateStore.isCaptivePauseActive(paths: paths))
        XCTAssertTrue(out.stdout.contains("Direct internet access restored"))
    }

    func testOffRequiresRoot() throws {
        let dir = try makeTempDir()
        let out = LifecycleController.turnOff(paths: VPNGuardPaths.under(root: dir.path), isRoot: false)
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
        XCTAssertTrue(out.stderr.contains("vpnguard-singbox"))
    }

    func testOffAwgStillRunningIsFailure() throws {
        let (out, _, _) = try runOffHelper(awgRunning: true)
        XCTAssertEqual(out.exitCode, 1)
        XCTAssertTrue(out.stderr.contains("vpnguard-awg"))
    }

    func testOffPkillAndBootoutTimeoutsDoNotCrash() throws {
        let (out, _, _) = try runOffHelper(bootoutTimedOut: true, pkillTimedOut: true)
        XCTAssertEqual(out.exitCode, 0)
        XCTAssertTrue(out.stdout.contains("Direct internet access restored"))
    }

    // MARK: - `vpnguard on [--force]`

    func testOnRequiresRoot() throws {
        let dir = try makeTempDir()
        let out = LifecycleController.turnOn(paths: VPNGuardPaths.under(root: dir.path), isRoot: false)
        XCTAssertEqual(out.exitCode, 1)
        XCTAssertTrue(out.stderr.contains("requires root"))
    }

    func testOnRejectsConflictsWithoutForceAndAllowsWithForce() throws {
        let dir = try makeTempDir()
        let paths = VPNGuardPaths.under(root: dir.path)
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
        let paths = VPNGuardPaths.under(root: dir.path)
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
        XCTAssertEqual(desiredStateAtPfBoot, .on, "desired_state=on must be persisted before vpnguard-pf-boot.sh on")
        XCTAssertFalse(PauseStateStore.isCaptivePauseActive(paths: paths))
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.singboxConfPath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.pfEgressFile))
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.activeServerMetaPath))

        // Verify ordering: pf-boot on --no-dns-sync -> pfctl -k (kill states) -> launchctl enable/start xray -> sing-box
        let pfBootIdx = runner.calls.firstIndex { $0.path == paths.pfBootScriptPath && $0.args == ["on", "--no-dns-sync"] }
        let killStatesIdx = runner.calls.firstIndex { $0.path == PFControl.pfctl && $0.args.first == "-k" }
        let stopOtherIdx = runner.calls.firstIndex { $0.args == ["disable", "system/com.vpnguard.awg"] }
        let startXrayIdx = runner.calls.firstIndex { $0.args == ["enable", "system/com.vpnguard.xray"] }
        let startSingboxIdx = runner.calls.firstIndex { $0.args == ["enable", "system/com.vpnguard.singbox"] }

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
        let paths = VPNGuardPaths.under(root: dir.path)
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
        let paths = VPNGuardPaths.under(root: dir.path)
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
        XCTAssertTrue(runner.calls.contains { $0.args == ["disable", "system/com.vpnguard.xray"] })
        XCTAssertTrue(runner.calls.contains { $0.args == ["enable", "system/com.vpnguard.awg"] })
    }

    func testOnDaemonFailureReturns1WhileKeepingPfArmed() throws {
        let dir = try makeTempDir()
        let paths = VPNGuardPaths.under(root: dir.path)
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

    // MARK: - `vpnguard dns-sync`

    func testDnsSyncRequiresRoot() throws {
        let dir = try makeTempDir()
        let out = LifecycleController.dnsSync(paths: VPNGuardPaths.under(root: dir.path), isRoot: false)
        XCTAssertEqual(out.exitCode, 1)
        let parsed = try JSONValue.parse(string: out.stderr)
        XCTAssertEqual(parsed["status"], .string("error"))
    }

    func testDnsSyncSkipsWhenProtectionNotActive() throws {
        let dir = try makeTempDir()
        let paths = VPNGuardPaths.under(root: dir.path)
        try DesiredState.write(.off, paths: paths)
        let runner = defaultOnRunner(paths: paths, pfArmed: false, singboxRunning: false)

        let out = LifecycleController.dnsSync(paths: paths, runner: runner, isRoot: true)
        XCTAssertEqual(out.exitCode, 0)
        let parsed = try JSONValue.parse(string: out.stdout)
        XCTAssertEqual(parsed["status"], .string("skipped"))
        XCTAssertEqual(parsed["message"], .string("Protection is not active"))
    }

    func testDnsSyncSucceedsWhenProtectionActive() throws {
        let dir = try makeTempDir()
        let paths = VPNGuardPaths.under(root: dir.path)
        try DesiredState.write(.on, paths: paths)
        let runner = defaultOnRunner(paths: paths, pfArmed: true, singboxRunning: true)

        let out = LifecycleController.dnsSync(paths: paths, runner: runner, isRoot: true)
        XCTAssertEqual(out.exitCode, 0)
        let parsed = try JSONValue.parse(string: out.stdout)
        XCTAssertEqual(parsed["status"], .string("ok"))
        XCTAssertTrue((parsed["message"]?.stringValue ?? "").contains("Synced DNS"))
    }

    // MARK: - `vpnguard resume-if-expired`

    func testResumeIfExpiredNoopWhenNoPause() throws {
        let dir = try makeTempDir()
        let paths = VPNGuardPaths.under(root: dir.path)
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
        let paths = VPNGuardPaths.under(root: dir.path)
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
        let paths = VPNGuardPaths.under(root: dir.path)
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

    // MARK: - `vpnguard pause` & `pause-watcher` (ADR 0002)

    func testPauseValidatesRootAndDuration() throws {
        let dir = try makeTempDir()
        let paths = VPNGuardPaths.under(root: dir.path)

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
        let paths = VPNGuardPaths.under(root: dir.path)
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
        XCTAssertTrue(out.stderr.contains("vpnguard-netwatch"))
        XCTAssertFalse(runner.calls.contains { $0.path == paths.pfBootScriptPath && $0.args == ["captive"] })
        XCTAssertFalse(PauseStateStore.isCaptivePauseActive(paths: paths))
    }

    func testPauseSucceedsWithoutCreatingPidFileAndCleansStalePidFile() throws {
        let dir = try makeTempDir()
        let paths = VPNGuardPaths.under(root: dir.path)
        try AtomicFile.writeText("99999\n", to: paths.pauseWatcherPidFile, mode: 0o644)

        let runner = RecordingCommandRunner()
        runner.handler = { path, args, _ in
            let base = (path as NSString).lastPathComponent
            if base == "launchctl" && args == ["print", "system/com.vpnguard.netwatch"] {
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
        let paths = VPNGuardPaths.under(root: dir.path)
        try writeSampleStore(paths: paths)
        var netwatchChecks = 0
        let runner = defaultOnRunner(paths: paths)
        let baseHandler = runner.handler
        runner.handler = { path, args, timeout in
            let base = (path as NSString).lastPathComponent
            if base == "launchctl" && args == ["print", "system/com.vpnguard.netwatch"] {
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

    func testPauseWatcherNoopReturnsZero() {
        let out = LifecycleController.pauseWatcherNoop()
        XCTAssertEqual(out.exitCode, 0)
    }
}
