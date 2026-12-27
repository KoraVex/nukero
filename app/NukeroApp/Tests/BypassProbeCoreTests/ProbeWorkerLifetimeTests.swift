import CoreRuntime
import Darwin
import Foundation
import NukeroSchema
import XCTest

/// The ephemeral Xray of a URL-test must never outlive the probe worker that started it.
final class ProbeWorkerLifetimeTests: XCTestCase {
    func testKillingATimedOutWorkerAlsoKillsItsXray() throws {
        let worker = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("nukero-probe")
        guard FileManager.default.isExecutableFile(atPath: worker.path) else {
            return XCTFail("nukero-probe is not built next to the tests: \(worker.path)")
        }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nukero-probe-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        // Stands in for Xray: records its PID, never listens, lives far longer than the worker's budget.
        let pidFile = dir.appendingPathComponent("pid")
        let fakeXray = dir.appendingPathComponent("xray")
        try "#!/bin/bash\necho $$ > '\(pidFile.path)'\nexec /bin/sleep 30\n".write(to: fakeXray, atomically: true, encoding: .utf8)
        try FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: fakeXray.path)

        let request: JSONValue = .object([
            "op": .string("probeServers"),
            "xrayBin": .string(fakeXray.path),
            "servers": .array([.object([
                "id": .string("a"), "name": .string("a"), "host": .string("203.0.113.10"),
                "ip": .string("203.0.113.10"), "port": .int(443),
                "xrayProbeOutbounds": .array([.object(["tag": .string("proxy"), "protocol": .string("vless")])]),
            ])]),
        ])
        let out = BoundedProcess().run(worker.path, [], stdin: try request.encodeData(pretty: false, sortedKeys: true), timeout: 1.0)
        XCTAssertTrue(out.timedOut, "the worker must still be waiting for Xray when it is killed: \(out.stdout)")

        let pid = try XCTUnwrap(pid_t(String(contentsOf: pidFile, encoding: .utf8).trimmingCharacters(in: .whitespacesAndNewlines)))
        guard pid > 1 else { return XCTFail("Invalid fake Xray PID") }
        var alive = true
        for _ in 0..<40 where alive {
            alive = kill(pid, 0) == 0
            if alive { usleep(50_000) }
        }
        if alive { _ = kill(pid, SIGKILL) }
        XCTAssertFalse(alive, "Xray \(pid) survived its worker")
    }
}
