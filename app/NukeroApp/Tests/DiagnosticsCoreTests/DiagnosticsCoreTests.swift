import CoreRuntime
import DiagnosticsCore
import Foundation
import LanCore
import NetWatchCore
import SandboxCore
import StateCore
import SysNetCore
import NukeroSchema
import XCTest

private struct MockDiagCommandRunner: CommandRunner {
    let output: String

    func run(_ path: String, _ args: [String], timeout: TimeInterval) -> CommandOutput {
        CommandOutput(status: 0, stdout: output)
    }
}

private final class StubDiagRunner: CommandRunner, @unchecked Sendable {
    var allowsConcurrentCommands = false
    var handler: ((String, [String], TimeInterval) -> CommandOutput)?

    func run(_ path: String, _ args: [String], timeout: TimeInterval) -> CommandOutput {
        if let handler {
            if (path as NSString).lastPathComponent == "sudo", args.count >= 2, args[0] == "-n" {
                return handler(args[1], Array(args.dropFirst(2)), timeout)
            }
            return handler(path, args, timeout)
        }
        return CommandOutput(status: 0, stdout: "")
    }
}

private struct StubDiagProber: BypassProbing {
    func resolveHostIPv4(_ host: String) -> [String] { ["203.0.113.10"] }
}

final class DiagnosticsCoreTests: XCTestCase {
    private var tmpDir: URL!
    private var paths: NukeroPaths!

    override func setUpWithError() throws {
        tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nukero-diag-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        paths = NukeroPaths.under(root: tmpDir.path)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpDir)
    }

    func testTailFileLinesMissingEmptyAndLargeMultibyteUTF8() throws {
        let missing = tmpDir.appendingPathComponent("missing.log").path
        XCTAssertTrue(LogTailer.tailFileLines(path: missing).contains("Файл не найден"))

        let empty = tmpDir.appendingPathComponent("empty.log").path
        try Data().write(to: URL(fileURLWithPath: empty))
        XCTAssertEqual(LogTailer.tailFileLines(path: empty), "(Лог пуст)")

        // Write > 100 KiB crossing multiple 8192-byte seek chunks with multibyte UTF-8
        let large = tmpDir.appendingPathComponent("large_utf8.log").path
        var content = ""
        content.reserveCapacity(120_000)
        for i in 0..<1500 {
            content.append(String(format: "line-%04d 🔒 Запись кириллицы №%d payload=abcdef0123456789\n", i, i))
        }
        try content.write(toFile: large, atomically: true, encoding: .utf8)

        let tail = LogTailer.tailFileLines(path: large, maxLines: 150)
        let lines = tail.components(separatedBy: .newlines)
        XCTAssertEqual(lines.count, 150)
        XCTAssertTrue(lines[0].hasPrefix("line-1350 "))
        XCTAssertTrue(lines[149].hasPrefix("line-1499 "))
        XCTAssertFalse(tail.contains("\u{FFFD}"))
        XCTAssertTrue(tail.contains("🔒 Запись кириллицы №1499"))
    }

    func testTailSkipsOversizedPartialLineAndRefusesLinks() throws {
        let file = tmpDir.appendingPathComponent("long.log")
        let link = tmpDir.appendingPathComponent("link.log")
        let content = String(repeating: "a", count: 600_000) + "\ncomplete\n"
        try content.write(to: file, atomically: true, encoding: .utf8)
        XCTAssertEqual(LogTailer.tailFileLines(path: file.path), "complete")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertFalse(LogTailer.tailFileLines(path: link.path).contains("complete"))
    }

    func testBuildLogsReportRedactsSecretsAndBoundsLines() throws {
        var sbContent = ""
        for i in 0..<200 {
            sbContent.append("line-\(i) uuid=11111111-2222-3333-4444-555555555555\n")
        }
        try AtomicFile.writeText(sbContent, to: paths.logSingboxPath, mode: 0o640)
        try AtomicFile.writeText("xray ok\n", to: paths.logXrayPath, mode: 0o640)
        try AtomicFile.writeText("pf ok\n", to: paths.logPfPath, mode: 0o640)
        try AtomicFile.writeText("pass out quick inet proto tcp from any to 198.51.100.42 port 443 group 889\n", to: paths.pfEgressFile, mode: 0o644)

        let runner = MockDiagCommandRunner(output: "pass out proto tcp to 198.51.100.42")
        let report = LogTailer.buildLogsReport(paths: paths, runner: runner, now: Date(timeIntervalSince1970: 1_700_000_000))

        let sbLines = (report["logs"]?["singbox"]?.stringValue ?? "").components(separatedBy: .newlines)
        XCTAssertEqual(sbLines.count, 150)
        XCTAssertTrue(sbLines[0].hasPrefix("line-50"))
        XCTAssertFalse((report["logs"]?["singbox"]?.stringValue ?? "").contains("11111111-2222-3333-4444-555555555555"))
        XCTAssertFalse((report["system"]?["pfRules"]?.stringValue ?? "").contains("198.51.100.42"))
        XCTAssertEqual(report["generatedAt"]?.stringValue, "2023-11-14T22:13:20Z")
    }

    func testLogRotationEnforces0640Ceiling() throws {
        let logPath = paths.logSingboxPath
        try AtomicFile.writeText(String(repeating: "a", count: 120), to: logPath, mode: 0o644)
        XCTAssertTrue(LogRotation.rotateDaemonLogIfNeeded(path: logPath, maxBytes: 50))

        var st = stat()
        XCTAssertEqual(lstat(logPath, &st), 0)
        XCTAssertEqual(st.st_mode & 0o007, 0, "Active log must never be world-accessible")
        XCTAssertEqual(lstat(logPath + ".1", &st), 0)
        XCTAssertEqual(st.st_mode & 0o007, 0, "Rotated .1 backup must never be world-accessible")
    }

    // MARK: - Stage 4c: StatusReporter & AuditRunner

    func testStatusReporterOnDecodesIntoSystemStatus() throws {
        try AtomicFile.writeText(
            #"{"activeId":"srv-1","preferredId":"srv-1","servers":[{"id":"srv-1","name":"Berlin","protocol":"vless","host":"203.0.113.10","resolvedIps":["203.0.113.10"],"port":443}]}"#,
            to: paths.serversFilePath,
            mode: 0o600
        )
        try AtomicFile.writeText("0123456789abcdef0123456789abcdef\n", to: paths.apiSecretPath, mode: 0o600)

        let runner = StubDiagRunner()
        runner.handler = { path, args, _ in
            let base = (path as NSString).lastPathComponent
            if base == "pfctl" && args == ["-s", "info"] {
                return CommandOutput(status: 0, stdout: "Status: Enabled\n")
            }
            if base == "pfctl" && args == ["-sr"] {
                return CommandOutput(status: 0, stdout: "anchor \"nukero\" all\n")
            }
            if base == "pfctl" && args == ["-a", "nukero", "-s", "rules", "-v"] {
                return CommandOutput(status: 0, stdout: "pass out quick on utun99 group 890\nblock return out quick all\n  [ Evaluations: 5 Packets: 12 Bytes: 100 States: 0 ]\n")
            }
            if base == "pfctl" && args == ["-a", "nukero/egress", "-s", "rules"] {
                return CommandOutput(status: 0, stdout: "pass out quick proto tcp from any to 203.0.113.10 port 443 group 889\n")
            }
            if base == "launchctl" && args == ["print", "system/com.nukero.xray"] {
                return CommandOutput(status: 0, stdout: "state = running\npid = 1001\n")
            }
            if base == "launchctl" && args == ["print", "system/com.nukero.singbox"] {
                return CommandOutput(status: 0, stdout: "state = running\npid = 1002\n")
            }
            if base == "launchctl" && args == ["print", "system/com.nukero.netwatch"] {
                return CommandOutput(status: 0, stdout: "state = running\npid = 1003\n")
            }
            if base == "ps" && args.contains("1001") {
                return CommandOutput(status: 0, stdout: "USER GROUP UID GID\n_nukero_proxy nukero-proxy 489 889\n")
            }
            if base == "ps" && args.contains("1002") {
                return CommandOutput(status: 0, stdout: "USER GROUP UID GID\nroot nukero-tun 0 890\n")
            }
            if base == "ifconfig" && args == ["utun99"] {
                return CommandOutput(status: 0, stdout: "utun99: flags=8051\n\tinet 172.19.0.1 --> 172.19.0.2\n")
            }
            if base == "netstat" && args == ["-rn", "-f", "inet"] {
                return CommandOutput(status: 0, stdout: "Destination Gateway Flags Netif\ndefault 192.168.1.1 UGScg en0\n")
            }
            if base == "netstat" && args == ["-rn", "-f", "inet6"] {
                return CommandOutput(status: 0, stdout: "Destination Gateway Flags Netif\n")
            }
            if base == "scutil" {
                return CommandOutput(status: 0, stdout: "")
            }
            return CommandOutput(status: 1, stdout: "")
        }

        func collect() -> StatusReportOutcome {
            StatusReporter.collect(
                fast: true,
                includeHumanText: true,
                paths: paths,
                runner: runner,
                prober: StubDiagProber(),
                isRoot: true,
                now: 1_700_000_000,
                portChecker: { _, _, _ in true }
            )
        }
        let out = collect()
        runner.allowsConcurrentCommands = true
        XCTAssertEqual(out, collect())
        runner.allowsConcurrentCommands = false
        XCTAssertEqual(out.exitCode, 0)
        XCTAssertTrue(out.isProtectionOn)
        XCTAssertTrue(out.humanText.contains("FAIL-CLOSED HEADLESS TUN PROTECTION ACTIVE"))

        let encoded = try out.json.encodeData(pretty: false, sortedKeys: false)
        let decoded = try JSONDecoder().decode(SystemStatus.self, from: encoded)
        XCTAssertTrue(decoded.isProtectionOn)
        XCTAssertEqual(decoded.activeServerId, "srv-1")
        XCTAssertEqual(decoded.activeServerName, "Berlin")
        XCTAssertEqual(decoded.pfBlockedPackets, 12)
        XCTAssertEqual(decoded.utunInterface, "utun99")
        XCTAssertEqual(decoded.netwatchActive, true)
        XCTAssertEqual(decoded.captivePauseActive, false)
        XCTAssertEqual(decoded.singboxRunning.gid, "890")
        let healthy = runner.handler
        for missing in [["utun99"], ["-sr"]] {
            runner.handler = { path, args, timeout in
                if args == missing { return CommandOutput(status: 1, stdout: "") }
                return healthy?(path, args, timeout) ?? CommandOutput(status: 1, stdout: "")
            }
            let degraded = StatusReporter.collect(fast: true, includeHumanText: false, paths: paths,
                runner: runner, prober: StubDiagProber(), isRoot: true, now: 1_700_000_000,
                portChecker: { _, _, _ in true })
            XCTAssertFalse(degraded.isProtectionOn)
        }
    }

    func testStatusReporterOffWithCaptivePause() throws {
        try AtomicFile.writeText("1700000300\n", to: paths.pauseUntilFile, mode: 0o644)
        try AtomicFile.writeText("tok-1\n", to: paths.pauseTokenFile, mode: 0o644)

        let runner = StubDiagRunner()
        runner.handler = { _, _, _ in CommandOutput(status: 1, stdout: "") }

        let out = StatusReporter.collect(
            fast: true,
            paths: paths,
            runner: runner,
            prober: StubDiagProber(),
            isRoot: false,
            now: 1_700_000_000
        )
        XCTAssertEqual(out.exitCode, 1)
        XCTAssertFalse(out.isProtectionOn)
        XCTAssertEqual(out.json["captivePauseActive"], .bool(true))
        XCTAssertEqual(out.json["pauseUntil"], .int(1_700_000_300))
    }

    func testAuditCheck14RootConsoleUserAndUnknown() {
        let runnerWith888 = StubDiagRunner()
        runnerWith888.handler = { path, args, _ in
            let base = (path as NSString).lastPathComponent
            if base == "stat" { return CommandOutput(status: 0, stdout: "alice\n") }
            if base == "id" { return CommandOutput(status: 0, stdout: "20 501 888\n") }
            return CommandOutput(status: 1, stdout: "")
        }
        let (_, stFail, _) = AuditRunner.check14SessionGID888(isRoot: true, env: [:], runner: runnerWith888)
        XCTAssertEqual(stFail, .fail)

        let runnerClean = StubDiagRunner()
        runnerClean.handler = { path, _, _ in
            let base = (path as NSString).lastPathComponent
            if base == "stat" { return CommandOutput(status: 0, stdout: "alice\n") }
            if base == "id" { return CommandOutput(status: 0, stdout: "20 501\n") }
            return CommandOutput(status: 1, stdout: "")
        }
        let (_, stPass, _) = AuditRunner.check14SessionGID888(isRoot: true, env: [:], runner: runnerClean)
        XCTAssertEqual(stPass, .pass)

        let runnerRootOnly = StubDiagRunner()
        runnerRootOnly.handler = { _, _, _ in CommandOutput(status: 0, stdout: "root\n") }
        let (_, stUnknown, _) = AuditRunner.check14SessionGID888(isRoot: true, env: [:], runner: runnerRootOnly)
        XCTAssertEqual(stUnknown, .unknown)
    }

    func testAuditRunnerAll16ChecksPass() throws {
        try AtomicFile.writeText("#!/bin/sh\n", to: paths.execHelperPath, mode: 0o755)
        try DesiredState.write(.on, paths: paths)

        let runner = StubDiagRunner()
        runner.handler = { path, args, _ in
            let base = (path as NSString).lastPathComponent
            if base == "pfctl" && args == ["-s", "info"] {
                return CommandOutput(status: 0, stdout: "Status: Enabled\n")
            }
            if base == "pfctl" && args == ["-sr"] {
                return CommandOutput(status: 0, stdout: "anchor \"nukero\" all\n")
            }
            if base == "pfctl" && args == ["-a", "nukero", "-s", "rules", "-v"] {
                return CommandOutput(status: 0, stdout: "block return out quick all group = 888\npass out quick on utun99 group = 890\nblock return out quick all\n")
            }
            if base == "pfctl" && args == ["-a", "nukero/egress", "-s", "rules"] {
                return CommandOutput(status: 0, stdout: "pass out quick proto tcp from any to 203.0.113.10 port 443 group 889\n")
            }
            if base == "pfctl" && args.contains("-T") && args.contains("show") {
                return CommandOutput(status: 0, stdout: "")
            }
            if base == "launchctl" && args == ["print", "system/com.nukero.xray"] {
                return CommandOutput(status: 0, stdout: "state = running\npid = 1001\n")
            }
            if base == "launchctl" && args == ["print", "system/com.nukero.netwatch"] {
                return CommandOutput(status: 0, stdout: "state = running\npid = 1003\n")
            }
            if base == "ps" && args.contains("1001") {
                return CommandOutput(status: 0, stdout: "USER GROUP UID GID\n_nukero_proxy nukero-proxy 489 889\n")
            }
            if base == "ifconfig" && args == ["utun99"] {
                return CommandOutput(status: 0, stdout: "utun99: flags=8051\n\tinet 172.19.0.1 --> 172.19.0.2\n")
            }
            if base == "stat" {
                return CommandOutput(status: 0, stdout: "alice\n")
            }
            if base == "id" {
                return CommandOutput(status: 0, stdout: "20 501\n")
            }
            if base == "route" {
                return CommandOutput(status: 0, stdout: "   gateway: 192.168.1.1\n")
            }
            if base == "netstat" || base == "scutil" {
                return CommandOutput(status: 0, stdout: "")
            }
            if base == "curl" && args.contains("https://api.ipify.org?format=json") {
                return CommandOutput(status: 0, stdout: #"{"ip":"198.51.100.20"}"#)
            }
            if base == "ipconfig" {
                return CommandOutput(status: 0, stdout: "192.168.1.1\n")
            }
            // Anti-LPE check 9: sudo -n helper /bin/ls
            if path == "/usr/local/bin/nukero-exec" || path == self.paths.execHelperPath {
                if args == ["/bin/ls"] {
                    return CommandOutput(status: 1, stdout: "", stderr: "SECURITY VIOLATION: root prohibited")
                }
            }
            // Helper audit-probe invocations
            if args.contains("audit-probe") {
                if args.contains("env") {
                    return CommandOutput(
                        status: 0,
                        stdout: #"{"HTTP_PROXY":"http://127.0.0.1:18089","http_proxy":"http://127.0.0.1:18089","ALL_PROXY":"socks5h://127.0.0.1:18088","all_proxy":"socks5h://127.0.0.1:18088","BROWSER":"/usr/local/bin/nukero-browser","CLAUDE":"1","TZ":"UTC"}"#
                    )
                }
                if args.contains("dual-mirror") {
                    return CommandOutput(status: 0, stdout: #"{"foreign":"198.51.100.20","mirror":"198.51.100.20"}"#)
                }
                // All direct bypass probes (happ, tcp, udp-dns) are sent and get no reply
                return CommandOutput(status: 1, stdout: "NUKERO_PROBE=noreply\n")
            }
            return CommandOutput(status: 1, stdout: "")
        }

        func collect() -> AuditRunOutcome {
            AuditRunner.run(
                includeHumanText: true,
                paths: paths,
                runner: runner,
                isRoot: true,
                env: [:],
                probeBinaryPath: "/usr/local/bin/nukero",
                portChecker: { _, _, _ in true },
                socks5Checker: { _, _ in (true, nil) },
                currentGroups: { [20, 501] },
                referenceIP: { "203.0.113.5" }
            )
        }
        let out = collect()
        runner.allowsConcurrentCommands = true
        XCTAssertEqual(out, collect())
        runner.allowsConcurrentCommands = false
        XCTAssertEqual(out.report.total, 16)
        XCTAssertEqual(out.report.passedCount, 16, "Failed checks: \(out.report.tests.filter { !$0.passed })")
        XCTAssertTrue(out.report.passed)
        XCTAssertEqual(out.exitCode, 0)
        XCTAssertTrue(out.humanText.contains("ALL 16 AUDIT TESTS PASSED"))
    }
}
