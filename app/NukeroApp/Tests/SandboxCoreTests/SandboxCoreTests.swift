import CoreRuntime
import Foundation
import SandboxCore
import SysNetCore
import NukeroSchema
import XCTest

private final class SandboxStubRunner: CommandRunner, @unchecked Sendable {
    private let lock = NSLock()
    private var recordedCalls: [(String, [String])] = []
    var calls: [(String, [String])] { lock.withLock { recordedCalls } }
    var handler: ((String, [String], TimeInterval) -> CommandOutput)?

    func run(_ path: String, _ args: [String], timeout: TimeInterval) -> CommandOutput {
        lock.withLock { recordedCalls.append((path, args)) }
        if let handler {
            if (path as NSString).lastPathComponent == "sudo", args.count >= 2, args[0] == "-n" {
                return handler(args[1], Array(args.dropFirst(2)), timeout)
            }
            return handler(path, args, timeout)
        }
        return CommandOutput(status: 0, stdout: "")
    }
}

final class SandboxCoreTests: XCTestCase {
    private var tmpDir: URL!
    private var paths: NukeroPaths!

    override func setUpWithError() throws {
        tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nukero-sandbox-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        paths = NukeroPaths.under(root: tmpDir.path)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpDir)
    }

    private func makeArmedRunner() -> SandboxStubRunner {
        let r = SandboxStubRunner()
        r.handler = { path, args, _ in
            let base = (path as NSString).lastPathComponent
            if base == "pfctl" && args == ["-s", "info"] {
                return CommandOutput(status: 0, stdout: "Status: Enabled\n")
            }
            if base == "pfctl" && args == ["-a", "nukero", "-s", "rules", "-v"] {
                return CommandOutput(status: 0, stdout: "block return out quick all\n")
            }
            if base == "curl" {
                return CommandOutput(status: 0, stdout: #"{"ip":"198.51.100.7","country":"DE"}"#)
            }
            return CommandOutput(status: 0, stdout: "")
        }
        return r
    }

    func testResolveActiveProxyUsesLoopbackDedicatedPorts() {
        let ep = SandboxProxy.resolveActiveProxy()
        XCTAssertEqual(ep.host, "127.0.0.1")
        XCTAssertEqual(ep.socksPort, 18088)
        XCTAssertEqual(ep.httpPort, 18089)
    }

    func testReadValidatedLanAllowIPsEnforcesSafetyAndDeduplicates() throws {
        let txt = paths.lanAllowTxtPath
        try AtomicFile.writeText("192.168.1.50\n10.0.0.5\n192.168.1.50\n8.8.8.8\nnot-an-ip\n", to: txt, mode: 0o644)
        let ips = SandboxRunner.readValidatedLanAllowIPs(txtPath: txt, requireRootOwner: false)
        XCTAssertEqual(ips, ["192.168.1.50", "10.0.0.5"])

        let (bypass, resolver) = SandboxRunner.buildChromiumLanBypassFlags(txtPath: txt, requireRootOwner: false)
        XCTAssertEqual(bypass, "--proxy-bypass-list=127.0.0.1;localhost;[::1];192.168.1.50;10.0.0.5")
        XCTAssertEqual(resolver, "--host-resolver-rules=MAP * ~NOTFOUND , EXCLUDE 127.0.0.1 , EXCLUDE 192.168.1.50 , EXCLUDE 10.0.0.5")

        // Group-writable file must be rejected
        chmod(txt, 0o664)
        XCTAssertEqual(SandboxRunner.readValidatedLanAllowIPs(txtPath: txt, requireRootOwner: false), [])

        // Symlink must be rejected via O_NOFOLLOW
        let linkPath = tmpDir.appendingPathComponent("symlink.txt").path
        try FileManager.default.createSymbolicLink(atPath: linkPath, withDestinationPath: txt)
        XCTAssertEqual(SandboxRunner.readValidatedLanAllowIPs(txtPath: linkPath, requireRootOwner: false), [])
    }

    func testPrepareRunRejectsRootAndEnforcesPreFlight() throws {
        let runner = makeArmedRunner()
        if case .success = SandboxRunner.prepareRun(command: ["/bin/echo", "hi"], paths: paths, runner: runner, isRoot: true, portChecker: { _, _, _ in true }) {
            XCTFail("Expected root execution to be rejected")
        }

        // Proxy ports down
        if case .success = SandboxRunner.prepareRun(command: ["/bin/echo", "hi"], paths: paths, runner: runner, isRoot: false, portChecker: { _, _, _ in false }) {
            XCTFail("Expected failure when proxy ports are down")
        }

        // Helper missing
        if case .success = SandboxRunner.prepareRun(command: ["/bin/echo", "hi"], paths: paths, runner: runner, isRoot: false, portChecker: { _, _, _ in true }) {
            XCTFail("Expected failure when helper binary is missing")
        }

        // Happy path
        try AtomicFile.writeText("#!/bin/sh\n", to: paths.execHelperPath, mode: 0o755)
        let res = SandboxRunner.prepareRun(
            command: ["/usr/bin/curl", "https://example.com"],
            noSocks: true,
            paths: paths,
            runner: runner,
            isRoot: false,
            portChecker: { _, _, _ in true }
        )
        switch res {
        case .failure(let err):
            XCTFail("Unexpected failure: \(err)")
        case .success(let plan):
            XCTAssertEqual(plan.helperPath, paths.execHelperPath)
            XCTAssertEqual(plan.argv, [paths.execHelperPath, "/usr/bin/curl", "https://example.com"])
            XCTAssertEqual(plan.extraEnv["NUKERO_NO_SOCKS"], "1")
        }
    }

    func testPrepareShellRejectsRootAndSetsPS1() throws {
        try AtomicFile.writeText("#!/bin/sh\n", to: paths.execHelperPath, mode: 0o755)
        let runner = makeArmedRunner()

        if case .success = SandboxRunner.prepareShell(paths: paths, runner: runner, isRoot: true, portChecker: { _, _, _ in true }) {
            XCTFail("Expected root shell to be rejected")
        }

        let res = SandboxRunner.prepareShell(
            noSocks: false,
            paths: paths,
            runner: runner,
            isRoot: false,
            env: ["SHELL": "/bin/zsh", "PS1": "$ "],
            portChecker: { _, _, _ in true }
        )
        switch res {
        case .failure(let err):
            XCTFail("Unexpected failure: \(err)")
        case .success(let plan):
            XCTAssertEqual(plan.argv, [paths.execHelperPath, "/bin/zsh", "-l"])
            XCTAssertEqual(plan.extraEnv["PS1"], "🛡️ [nukero] $ ")
        }
    }

    func testWatchDetectsFlapAndReconnect() {
        let runner = makeArmedRunner()
        // Sequence: tick 1 connected (socks+http), tick 2 disconnected (socks fails), tick 3 reconnected (socks+http)
        var checks = [true, true, false, true, true]
        var lines: [String] = []

        let rc = SandboxRunner.watch(
            interval: 0.5,
            runner: runner,
            portChecker: { _, _, _ in
                checks.isEmpty ? true : checks.removeFirst()
            },
            sleepFn: { _ in },
            output: { lines.append($0) },
            maxIterations: 3
        )
        XCTAssertEqual(rc, 0)
        XCTAssertTrue(lines.contains { $0.contains("Initial State: CONNECTED") })
        XCTAssertTrue(lines.contains { $0.contains("VPN FLAP DETECTED") })
        XCTAssertTrue(lines.contains { $0.contains("VPN RECONNECTED") && $0.contains("DE") })
        let notifyCalls = runner.calls.filter { $0.0 == "/usr/bin/osascript" }
        XCTAssertEqual(notifyCalls.count, 2)
        XCTAssertFalse(lines.contains { $0.contains("Kill-switch active") })
        XCTAssertTrue(notifyCalls.first?.1.last?.contains("Check VPN and kill-switch status") == true)
    }
}
