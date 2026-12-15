import CoreRuntime
import Foundation
@testable import ServerCore
import NukeroSchema
import XCTest

/// Stage 1 (P0-1): the daemon's Xray config must always carry the canonical `log` — a stale
/// `log.error` file path (e.g. a legacy log) makes the unprivileged daemon fail with permission denied.
final class XrayLogNormalizationTests: XCTestCase {
    /// Captures the exact file content handed to `nukero-xray run -test -c <file>`.
    private final class CapturingRunner: CommandRunner, @unchecked Sendable {
        var validated: [Data] = []
        func run(_ path: String, _ args: [String], timeout: TimeInterval) -> CommandOutput {
            if let i = args.firstIndex(of: "-c"), i + 1 < args.count,
               let d = FileManager.default.contents(atPath: args[i + 1]) {
                validated.append(d)
            }
            return CommandOutput(status: 0, stdout: "", stderr: "")
        }
    }

    private var tmp: URL!
    private var paths: NukeroPaths!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("xraylog-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true, attributes: [.posixPermissions: 0o700])
        paths = NukeroPaths(
            runDir: tmp.appendingPathComponent("run").path,
            etcDir: tmp.appendingPathComponent("etc").path,
            dbDir: tmp.appendingPathComponent("db").path,
            logDir: tmp.appendingPathComponent("log").path
        )
        try FileManager.default.createDirectory(atPath: paths.etcDir, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmp)
    }

    private func base(log: JSONValue?) -> [String: JSONValue] {
        var cfg: [String: JSONValue] = [
            "inbounds": .array([.object([
                "tag": .string("socks-in"), "protocol": .string("socks"), "listen": .string("127.0.0.1"), "port": .int(18088),
                "settings": .object(["auth": .string("noauth"), "udp": .bool(true), "ip": .string("127.0.0.1")]),
            ])]),
            "outbounds": .array([.object(["tag": .string("proxy"), "protocol": .string("vless")])]),
        ]
        if let log { cfg["log"] = log }
        return cfg
    }

    private var variants: [(String, JSONValue?)] {
        [
            ("legacy log.error", .object(["error": .string("/var/log/vpnguard-xray.log"), "loglevel": .string("warning")])),
            ("current log.error", .object(["error": .string(paths.logXrayPath), "loglevel": .string("warning")])),
            ("missing log", nil),
            ("log.access file", .object(["access": .string("/tmp/access.log"), "loglevel": .string("debug")])),
        ]
    }

    func testPrepareForDaemonAlwaysYieldsCanonicalLog() {
        for (name, log) in variants {
            let prepared = XrayConfigBuilder.prepareForDaemon(base(log: log), paths: paths)
            XCTAssertEqual(prepared["log"], XrayConfigBuilder.canonicalLogConfig(), name)
            // idempotent
            let again = XrayConfigBuilder.prepareForDaemon(prepared, paths: paths)
            XCTAssertEqual(again, prepared, name)
        }
    }

    func testNormalizeDaemonConfigReportsLogChangeOnlyOnce() {
        for (name, log) in variants {
            var cfg = base(log: log)
            XCTAssertTrue(XrayConfigBuilder.normalizeDaemonConfig(&cfg), name)
            XCTAssertFalse(XrayConfigBuilder.normalizeDaemonConfig(&cfg), "\(name): second pass must be a no-op")
        }
    }

    func testNormalizeInstalledXrayFileMigratesLegacyLog() throws {
        let legacy = base(log: .object(["error": .string("/var/log/vpnguard-xray.log"), "loglevel": .string("warning")]))
        try JSONValue.object(legacy).encodeData(pretty: true, sortedKeys: false)
            .write(to: URL(fileURLWithPath: paths.xrayConfPath))
        let runner = CapturingRunner()
        XCTAssertEqual(try XrayConfigBuilder.normalizeInstalledXrayFile(paths: paths, runner: runner), "migrated")
        let written = try JSONValue.parse(data: Data(contentsOf: URL(fileURLWithPath: paths.xrayConfPath))).objectValue
        XCTAssertEqual(written?["log"], XrayConfigBuilder.canonicalLogConfig())
        XCTAssertEqual(try XrayConfigBuilder.normalizeInstalledXrayFile(paths: paths, runner: runner), "unchanged")
    }

    func testActivatorValidatesExactlyWhatItWrites() throws {
        // validateConfig must be fed the prepared object: the validated bytes carry the same log as the file written.
        let legacy = base(log: .object(["error": .string("/var/log/vpnguard-xray.log")]))
        let runner = CapturingRunner()
        let prepared = XrayConfigBuilder.prepareForDaemon(legacy, paths: paths)
        XCTAssertTrue(XrayConfigBuilder.validateConfig(prepared, paths: paths, runner: runner).ok)
        let validated = try XCTUnwrap(runner.validated.first)
        let obj = try JSONValue.parse(data: validated).objectValue
        XCTAssertEqual(obj?["log"], XrayConfigBuilder.canonicalLogConfig())
        // and a config with a stale log is itself validated in canonical form (no silent divergence)
        let rawRunner = CapturingRunner()
        _ = XrayConfigBuilder.validateConfig(legacy, paths: paths, runner: rawRunner)
        let rawObj = try JSONValue.parse(data: XCTUnwrap(rawRunner.validated.first)).objectValue
        XCTAssertEqual(rawObj?["log"], prepared["log"])
    }
}
