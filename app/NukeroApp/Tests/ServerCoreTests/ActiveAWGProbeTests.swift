import CoreRuntime
import Foundation
@testable import ServerCore
import NukeroSchema
import StateCore
import XCTest

/// Invariant: the ACTIVE AmneziaWG server is never handshake-probed — a second
/// handshake with the same key would move the peer's endpoint and break the live tunnel.
final class ActiveAWGProbeTests: XCTestCase {
    private struct Prober: BypassProbing, Sendable {
        let onPing: @Sendable ([[String: JSONValue]]) -> [ProbeServerResult]
        func resolveHostIPv4(_ host: String) -> [String] { ["203.0.113.10"] }
        func physicalDefaultInterface() -> String? { "en0" }
        func resolveIPv4DirectViaGID890(hostname: String, dnsServers: [String], timeout: TimeInterval) -> [String] { [] }
        func pingServersViaGID890(servers: [[String: JSONValue]], timeout: TimeInterval, settings: PingSettings?) -> [ProbeServerResult] { onPing(servers) }
    }
    private final class Runner: CommandRunner, @unchecked Sendable {
        let running: Bool
        init(running: Bool) { self.running = running }
        func run(_ path: String, _ args: [String], timeout: TimeInterval) -> CommandOutput {
            if path == "/bin/launchctl", args.contains("system/com.nukero.awg") {
                return running
                    ? CommandOutput(status: 0, stdout: "\tpid = 4242\n\tstate = running\n")
                    : CommandOutput(status: 113, stdout: "", stderr: "not found")
            }
            if path == "/bin/ps" { return CommandOutput(status: 0, stdout: "_nukero_proxy nukero-proxy nukero-awg\n") }
            return CommandOutput(status: 0, stdout: "")
        }
    }
    private final class Seen: @unchecked Sendable {
        private let lock = NSLock()
        private var ids: [String] = []
        func add(_ new: [String]) { lock.lock(); ids += new; lock.unlock() }
        var all: [String] { lock.lock(); defer { lock.unlock() }; return ids }
    }

    private var tmp: URL!
    private var paths: NukeroPaths!
    private let now: TimeInterval = 1_700_000_100

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("awg-active-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        paths = NukeroPaths.under(root: tmp.path)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: tmp) }

    private func writeStatus(_ obj: [String: JSONValue]?) throws {
        guard let obj else { return }
        try AtomicFile.write(try JSONValue.object(obj).encodeData(), to: paths.awgStatusPath, mode: 0o644)
    }

    private func server(_ id: String, proto: String) -> [String: JSONValue] {
        ["id": .string(id), "name": .string(id), "protocol": .string(proto), "host": .string("awg.example.com"),
         "port": .int(51820), "resolvedIps": .array([.string("203.0.113.70")])]
    }

    private func ping(status: [String: JSONValue]?, running: Bool = true) throws -> (probed: [String], active: [String: JSONValue]) {
        try writeStatus(status)
        let seen = Seen()
        let prober = Prober { servers in
            seen.add(servers.compactMap { $0["id"]?.stringValue })
            return servers.map { ProbeServerResult(id: $0["id"]?.stringValue ?? "", name: "", host: "", ip: nil, port: 0, latencyMs: 9, reachable: true, error: nil) }
        }
        let results = ServerCommands.pingServers(
            servers: [server("awg-active", proto: "amneziawg"), server("awg-other", proto: "amneziawg")],
            activeId: "awg-active", paths: paths, runner: Runner(running: running), prober: prober, now: now)
        let active = try XCTUnwrap(results.compactMap { $0.objectValue }.first { $0["id"]?.stringValue == "awg-active" },
                                   "the active server must still be reported")
        return (seen.all, active)
    }

    func testActiveAWGIsProbedOnceLikeAnyServerWhenDaemonIsNotRunning() throws {
        // No live tunnel (VPN off, captive pause, other engine): a handshake probe is safe and shows availability.
        let fresh: [String: JSONValue] = ["pid": .int(4242), "up": .bool(true), "lastHandshakeUnix": .int(Int64(now) - 15)]
        for status in [nil, fresh] as [[String: JSONValue]?] {
            try? FileManager.default.removeItem(atPath: paths.awgStatusPath)
            let r = try ping(status: status, running: false)
            XCTAssertEqual(r.probed.filter { $0 == "awg-active" }.count, 1)
            XCTAssertEqual(r.probed.filter { $0 == "awg-other" }.count, 1)
            XCTAssertEqual(r.active["reachable"]?.boolValue, true)
        }
    }

    func testActiveAWGIsNeverProbedWhileTheDaemonRuns() throws {
        let fresh: [String: JSONValue] = ["pid": .int(4242), "up": .bool(true),
                                          "lastHandshakeUnix": .int(Int64(now) - 15), "handshakeRttMs": .int(37)]
        let stale: [String: JSONValue] = ["pid": .int(4242), "up": .bool(true),
                                          "lastHandshakeUnix": .int(Int64(now) - 3600)]
        let foreign: [String: JSONValue] = ["pid": .int(1), "up": .bool(true), "lastHandshakeUnix": .int(Int64(now) - 5)]
        let cases: [(String, [String: JSONValue]?, Bool, String, Bool?)] = [
            ("missing status", nil, true, "unknown", false),
            ("foreign pid", foreign, true, "unknown", false),
            ("stale handshake", stale, true, "stale", false),
            ("fresh handshake", fresh, true, "up", true),
        ]
        for (name, status, running, state, reachable) in cases {
            try? FileManager.default.removeItem(atPath: paths.awgStatusPath)
            let r = try ping(status: status, running: running)
            XCTAssertEqual(r.probed.filter { $0 == "awg-active" }.count, 0, "\(name): active AWG reached the probe worker")
            XCTAssertTrue(r.probed.contains("awg-other"), "\(name): inactive AWG servers are still probed")
            XCTAssertEqual(r.active["state"]?.stringValue, state, name)
            XCTAssertEqual(r.active["reachable"]?.boolValue, reachable, name)
            if state == "unknown" {
                XCTAssertTrue(r.active["latencyMs"] == .null, name)
                XCTAssertNotNil(r.active["error"]?.stringValue, name)
            }
        }
    }
}
