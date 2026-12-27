import XCTest
@testable import NukeroApp

extension NukeroAppTests {
    func testCLIExecutorNonBlockingPipesLargeOutputStdinAndTimeoutWithoutFDLeak() async throws {
        let shExec = CLIExecutor(executablePath: "/bin/sh", argumentsPrefix: ["-c"])

        // 1. Large stdout + stdin round-trip (> 200 KB crosses multiple pipe buffers)
        let largeInput = Data(repeating: UInt8(ascii: "A"), count: 220_000)
        let echoRes = await shExec.execute(arguments: ["cat"], stdinData: largeInput, timeout: 5.0)
        XCTAssertEqual(echoRes.exitCode, 0)
        XCTAssertEqual(echoRes.stdout.utf8.count, 220_000)

        // 2. Timeout when child ignores SIGTERM and holds stdout/stderr open
        func openFDCount() -> Int {
            let maxFD = Int(getdtablesize())
            var count = 0
            for fd in 0..<min(maxFD, 4096) {
                if fcntl(Int32(fd), F_GETFD) != -1 {
                    count += 1
                }
            }
            return count
        }

        let fdsBefore = openFDCount()
        let start = Date()
        for _ in 0..<3 {
            let res = await shExec.execute(
                arguments: ["trap '' TERM; printf 'partial-out'; sleep 1.2"],
                timeout: 0.12
            )
            XCTAssertEqual(res.exitCode, -2)
            XCTAssertTrue(res.stderr.contains("таймаут"))
        }
        let elapsed = Date().timeIntervalSince(start)
        // 3 sequential 0.12s timeouts must return in << 1.2s (not waiting for the 1.2s sleep!)
        XCTAssertLessThan(elapsed, 1.0)

        // Allow Foundation internal dispatch cleanup a brief moment, then verify pipe FDs did not leak
        try await Task.sleep(nanoseconds: 100_000_000)
        let fdsAfter = openFDCount()
        XCTAssertLessThanOrEqual(fdsAfter, fdsBefore + 2, "Expected no pipe FD leak across repeated CLI timeouts")
    }

    func testLaunchAtLoginManagerSerializesXMLPlistSafelyAndSurfacesErrors() throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("nukero-login-\(UUID().uuidString)")
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmpDir.path)
            try? fm.removeItem(at: tmpDir)
        }

        let plistURL = tmpDir.appendingPathComponent("com.nukero.app.plist")
        let trickyAppPath = "/Users/O'Brien & Co <Dev>/Nukero.app"
        let enabled = try LaunchAtLoginManager.shared.updateEnabled(true, plistURL: plistURL, appPath: trickyAppPath)
        XCTAssertTrue(enabled)
        XCTAssertTrue(LaunchAtLoginManager.shared.isEnabled(plistURL: plistURL))

        let rawData = try Data(contentsOf: plistURL)
        let parsed = try PropertyListSerialization.propertyList(from: rawData, options: [], format: nil) as? [String: Any]
        XCTAssertEqual(parsed?["Label"] as? String, "com.nukero.app")
        XCTAssertEqual(parsed?["ProgramArguments"] as? [String], ["/usr/bin/open", "-a", trickyAppPath])
        XCTAssertEqual(parsed?["RunAtLoad"] as? Bool, true)

        let disabled = try LaunchAtLoginManager.shared.updateEnabled(false, plistURL: plistURL)
        XCTAssertFalse(disabled)
        XCTAssertFalse(fm.fileExists(atPath: plistURL.path))

        // Disabling again when already absent must succeed cleanly (no-op)
        XCTAssertNoThrow(try LaunchAtLoginManager.shared.updateEnabled(false, plistURL: plistURL))

        // Read-only directory must throw instead of silently swallowing the error
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: tmpDir.path)
        XCTAssertThrowsError(try LaunchAtLoginManager.shared.updateEnabled(true, plistURL: plistURL, appPath: trickyAppPath))
        XCTAssertNotNil(LaunchAtLoginManager.shared.lastError)
    }

    func testLocalRepoUpdaterEnforcesScriptTimeoutAndTerminatesProcess() async throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("nukero-updater-\(UUID().uuidString)")
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let scriptURL = tmpDir.appendingPathComponent("update.sh")
        let hungScript = """
        #!/bin/bash
        sleep 30
        """
        try hungScript.write(to: scriptURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let started = Date()
        do {
            _ = try await LocalRepoUpdater.shared.runUpdateScript(repoPath: tmpDir.path, timeout: 0.25)
            XCTFail("Expected hung update.sh to throw timeout error")
        } catch {
            let elapsed = Date().timeIntervalSince(started)
            XCTAssertLessThan(elapsed, 3.0)
            XCTAssertTrue(error.localizedDescription.contains("Превышено время ожидания"), "Unexpected error: \(error.localizedDescription)")
        }
    }

    func testUpdateLogIsPrivateRedactedAndReplaced() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nukero-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("Nukero/update.log").path
        LocalRepoUpdater.saveUpdateLog("old run", path: path)
        LocalRepoUpdater.saveUpdateLog("[!] failed vless://00000000-0000-0000-0000-000000000000@example.com:443", path: path)
        let text = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertTrue(text.contains("[!] failed"))
        XCTAssertFalse(text.contains("old run"))
        XCTAssertFalse(text.contains("00000000-0000"))
        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }
}

extension AmneziaWGAppTests {
    func testPrivilegedBackendTransportFactoryAndInjection() {
        struct StubXPCTransport: PrivilegedBackendTransport {
            var transportKind: PrivilegedBackendTransportKind { .xpcHelper }
            func execute(arguments: [String], stdinData: Data?, timeout: TimeInterval) async -> CLIResult {
                CLIResult(exitCode: 0, stdout: "", stderr: "")
            }
        }

        let defaultTransport = PrivilegedBackendTransportFactory.makeDefault()
        XCTAssertEqual(defaultTransport.transportKind, .sudoCLI)
        XCTAssertTrue(defaultTransport is SudoCLIExecutor)

        let defaultService = NukeroService()
        XCTAssertEqual(defaultService.transportKind, .sudoCLI)

        let xpcService = NukeroService(executor: StubXPCTransport())
        XCTAssertEqual(xpcService.transportKind, .xpcHelper)
    }
}
