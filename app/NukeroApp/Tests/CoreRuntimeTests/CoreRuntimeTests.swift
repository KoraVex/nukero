import CoreRuntime
import Darwin
import Foundation
import NukeroSchema
import XCTest

final class CoreRuntimeTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nukero-coreruntime-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testJSONValueDistinguishesBoolIntDoubleAndNull() throws {
        let json = #"{"b":true,"i":1,"d":1.5,"n":null,"s":"ok","a":[false,0,2.5]}"#
        let parsed = try JSONValue.parse(string: json)
        XCTAssertEqual(parsed["b"], .bool(true))
        XCTAssertEqual(parsed["i"], .int(1))
        XCTAssertEqual(parsed["d"], .double(1.5))
        XCTAssertEqual(parsed["n"], .null)
        XCTAssertNotEqual(parsed["b"], .int(1))
        XCTAssertNotEqual(parsed["i"], .bool(true))
        XCTAssertEqual(parsed["a"]?[0], .bool(false))
        XCTAssertEqual(parsed["a"]?[1], .int(0))
        XCTAssertEqual(parsed["a"]?[2], .double(2.5))
    }

    func testExplicitNullEncodesNullInsteadOfOmittingKey() throws {
        let ping = ServerPingResult(
            id: "s1",
            name: "Test",
            host: "example.com",
            ip: nil,
            port: 443,
            latencyMs: nil,
            reachable: false,
            error: nil
        )
        let data = try JSONEncoder().encode(ping)
        let parsed = try JSONValue.parse(data: data)
        XCTAssertEqual(parsed["ip"], .null)
        XCTAssertEqual(parsed["latencyMs"], .null)
        XCTAssertEqual(parsed["error"], .null)
    }

    func testSecretRedactorCoversAllCategories() {
        let input = """
        vless://11111111-2222-3333-4444-555555555555@relay.example.com:443?pbk=SECRET_PBK#tag
        vpn://SECRET_AMNEZIA_KEY
        PrivateKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
        I1 = <b 0x1234>
        private_key=BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=
        Bearer my_secret_token.123
        {"headerProtectionKey": "HPK_SECRET", "password": "PW_SECRET"}
        203.0.113.42
        """
        let redacted = SecretRedactor.redact(input, extraSecrets: ["203.0.113.42", "relay.example.com"])
        XCTAssertTrue(redacted.contains("vless://[REDACTED]"))
        XCTAssertTrue(redacted.contains("vpn://[REDACTED]"))
        XCTAssertTrue(redacted.contains("PrivateKey = [REDACTED]"))
        XCTAssertTrue(redacted.contains("I1 = [REDACTED]"))
        XCTAssertTrue(redacted.contains("private_key=[REDACTED]"))
        XCTAssertTrue(redacted.contains("Bearer [REDACTED_SECRET]"))
        XCTAssertTrue(redacted.contains(#""headerProtectionKey": "[REDACTED]""#))
        XCTAssertTrue(redacted.contains(#""password": "[REDACTED]""#))
        XCTAssertTrue(redacted.contains("[REDACTED_SERVER]"))
        XCTAssertFalse(redacted.contains("SECRET_PBK"))
        XCTAssertFalse(redacted.contains("HPK_SECRET"))
        XCTAssertFalse(redacted.contains("203.0.113.42"))
    }

    func testRedactionConsumesEscapedJSONQuotesAndCompleteBearerToken() {
        let raw = #"{"password":"one\"two","encryption":"a\\\"b","name":"ok"}"#
        XCTAssertEqual(SecretRedactor.redact(raw), #"{"password":"[REDACTED]","encryption":"[REDACTED]","name":"ok"}"#)
        XCTAssertEqual(SecretRedactor.redact("Bearer abc+/~xyz== end"), "Bearer [REDACTED_SECRET] end")
    }

    func testAtomicFilePermissionsAndPrivateValidationDir() throws {
        let dir = try makeTempDir()
        let file = dir.appendingPathComponent("secret.json").path
        try AtomicFile.writeText("{\"k\":\"v\"}\n", to: file, mode: 0o600)
        var st = stat()
        XCTAssertEqual(lstat(file, &st), 0)
        XCTAssertEqual(st.st_mode & 0o777, 0o600)

        let paths = NukeroPaths.under(root: dir.path)
        let handle = try PrivateValidationDir.create(prefix: "nukero-test-", data: Data("{}".utf8), paths: paths)
        defer { handle.cleanup() }
        var dirSt = stat()
        var fileSt = stat()
        XCTAssertEqual(lstat(handle.directory, &dirSt), 0)
        XCTAssertEqual(dirSt.st_mode & 0o777, 0o700)
        XCTAssertEqual(lstat(handle.filePath, &fileSt), 0)
        XCTAssertEqual(fileSt.st_mode & 0o777, 0o600)
    }

    func testApiSecretStorePersistsStableHexToken() throws {
        let dir = try makeTempDir()
        let paths = NukeroPaths.under(root: dir.path)
        let first = ApiSecretStore.getOrCreate(paths: paths)
        let second = ApiSecretStore.getOrCreate(paths: paths)
        XCTAssertEqual(first.count, 32)
        XCTAssertEqual(first, second)
    }

    func testBoundedProcessCapturesOutputStdinAndEnforcesTimeout() {
        let runner = BoundedProcess()
        let echo = runner.run("/bin/echo", ["hello-nukero"], timeout: 5)
        XCTAssertTrue(echo.succeeded)
        XCTAssertEqual(echo.stdout.trimmingCharacters(in: .whitespacesAndNewlines), "hello-nukero")

        let cat = runner.run("/bin/cat", [], stdin: Data("ping-payload".utf8), timeout: 5)
        XCTAssertTrue(cat.succeeded)
        XCTAssertEqual(cat.stdout, "ping-payload")

        let timed = runner.run("/bin/sleep", ["5"], timeout: 0.2)
        XCTAssertFalse(timed.succeeded)
        XCTAssertTrue(timed.timedOut)
    }

    func testBoundedProcessDrainsBothStreamsWhileWritingLargeInput() {
        let input = Data(repeating: 65, count: 1024 * 1024)
        let result = BoundedProcess(maxOutputBytes: 128).run(
            "/bin/sh", ["-c", "/usr/bin/tee /dev/stderr | /usr/bin/wc -c"],
            stdin: input, timeout: 5
        )
        XCTAssertTrue(result.succeeded)
        XCTAssertEqual(result.stdout.trimmingCharacters(in: .whitespacesAndNewlines), String(input.count))
        XCTAssertEqual(result.stderr, String(repeating: "A", count: 128))
    }

    func testBoundedProcessEnforcesDeadlineDuringContinuousOutput() {
        let start = ProcessInfo.processInfo.systemUptime
        let result = BoundedProcess(maxOutputBytes: 128).run(
            "/bin/sh", ["-c", "/usr/bin/yes & /usr/bin/yes >&2 & wait"], timeout: 0.4
        )
        XCTAssertTrue(result.timedOut)
        XCTAssertEqual(result.stdout.utf8.count, 128)
        XCTAssertLessThan(ProcessInfo.processInfo.systemUptime - start, 3)
    }

    func testStateLockReentrancyAndUnlinkRecovery() throws {
        let dir = try makeTempDir()
        let lockPath = dir.appendingPathComponent("state.lock").path

        let value: Int = try StateLock.withLock(timeout: 2.0, lockPath: lockPath) {
            try StateLock.withLock(timeout: 2.0, lockPath: lockPath) {
                42
            }
        }
        XCTAssertEqual(value, 42)

        // Removing the lock file between acquisitions must still succeed cleanly.
        try? FileManager.default.removeItem(atPath: lockPath)
        let second = try StateLock.withLock(timeout: 2.0, lockPath: lockPath) { 99 }
        XCTAssertEqual(second, 99)
    }

    func testBoundedStdinRespectsLimitAndRejectsEmpty() throws {
        var fds: [Int32] = [-1, -1]
        XCTAssertEqual(pipe(&fds), 0)
        let payload = Data("  hello  \n".utf8)
        payload.withUnsafeBytes { raw in
            if let base = raw.baseAddress { _ = Darwin.write(fds[1], base, raw.count) }
        }
        close(fds[1])
        let read = try BoundedStdin.read(fd: fds[0], maxBytes: 64)
        close(fds[0])
        XCTAssertEqual(read, "hello")

        XCTAssertEqual(pipe(&fds), 0)
        let big = Data(repeating: 0x41, count: 20)
        big.withUnsafeBytes { raw in
            if let base = raw.baseAddress { _ = Darwin.write(fds[1], base, raw.count) }
        }
        close(fds[1])
        XCTAssertThrowsError(try BoundedStdin.read(fd: fds[0], maxBytes: 10))
        close(fds[0])
    }

    func testLogRotationEnforces0640CeilingAndPreserves0600() throws {
        let dir = try makeTempDir()
        let wideLog = dir.appendingPathComponent("wide.log").path
        try Data(repeating: 0x61, count: 200).write(to: URL(fileURLWithPath: wideLog))
        chmod(wideLog, 0o644)

        XCTAssertTrue(LogRotation.rotateDaemonLogIfNeeded(path: wideLog, maxBytes: 100))
        var stNew = stat(), stBak = stat()
        XCTAssertEqual(lstat(wideLog, &stNew), 0)
        XCTAssertEqual(lstat(wideLog + ".1", &stBak), 0)
        XCTAssertEqual(stNew.st_mode & 0o777, 0o640)
        XCTAssertEqual(stBak.st_mode & 0o777, 0o640)

        let narrowLog = dir.appendingPathComponent("narrow.log").path
        try Data(repeating: 0x62, count: 200).write(to: URL(fileURLWithPath: narrowLog))
        chmod(narrowLog, 0o600)
        XCTAssertTrue(LogRotation.rotateDaemonLogIfNeeded(path: narrowLog, maxBytes: 100))
        XCTAssertEqual(lstat(narrowLog, &stNew), 0)
        XCTAssertEqual(lstat(narrowLog + ".1", &stBak), 0)
        XCTAssertEqual(stNew.st_mode & 0o777, 0o600)
        XCTAssertEqual(stBak.st_mode & 0o777, 0o600)
    }

    func testInPlaceRotationPreservesPrivateModeAndDaemonRotationSkipsLinks() throws {
        let dir = try makeTempDir()
        let log = dir.appendingPathComponent("private.log").path
        try AtomicFile.writeText("private", to: log, mode: 0o600)
        let link = dir.appendingPathComponent("link.log").path
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: log)
        XCTAssertFalse(LogRotation.rotateDaemonLogIfNeeded(path: link, maxBytes: 1))
        XCTAssertTrue(LogRotation.rotateInPlaceIfNeeded(path: log, maxBytes: 1))
        var backup = stat()
        XCTAssertEqual(lstat(log + ".1", &backup), 0)
        XCTAssertEqual(backup.st_mode & 0o777, 0o600)
        XCTAssertEqual(try String(contentsOfFile: log + ".1", encoding: .utf8), "private")
        XCTAssertEqual(try String(contentsOfFile: log, encoding: .utf8), "")
    }

    func testDesiredStateReadWrite() throws {
        let dir = try makeTempDir()
        let paths = NukeroPaths.under(root: dir.path)
        XCTAssertEqual(DesiredState.read(paths: paths), .on)
        try DesiredState.write(.off, paths: paths)
        XCTAssertEqual(DesiredState.read(paths: paths), .off)
        XCTAssertThrowsError(try DesiredState.write(raw: "invalid", paths: paths))
    }
}
