import CoreRuntime
import Foundation
import NukeroSchema
@testable import ServerCore
import XCTest

/// An automatic switch decided on older state must change nothing; the CLI checks under StateLock.
final class StaleActivationTests: XCTestCase {
    private var tmp: URL!
    private var paths: NukeroPaths!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("stale-act-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        paths = NukeroPaths.under(root: tmp.path)
        for dir in [paths.etcDir, paths.dbDir, paths.runDir] {
            try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        }
        let store: [String: JSONValue] = [
            "servers": .array([
                .object(["id": .string("a"), "name": .string("A"), "protocol": .string("vless")]),
                .object(["id": .string("b"), "name": .string("B"), "protocol": .string("vless")]),
            ]),
            "activeId": .string("a"),
            "preferredId": .string("a"),
        ]
        try AtomicFile.write(try JSONValue.object(store).encodeData(), to: paths.serversFilePath, mode: 0o600)
        try AtomicFile.writeText("on\n", to: paths.desiredStatePath, mode: 0o644)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: tmp) }

    private func request(_ expect: ActivationExpectation?, origin: String = "failover") throws -> String {
        var obj: [String: JSONValue] = ["id": .string("b"), "origin": .string(origin)]
        if let expect {
            obj["expect"] = try JSONValue.parse(data: JSONEncoder().encode(expect))
        }
        return String(decoding: try JSONValue.object(obj).encodeData(), as: UTF8.self)
    }

    private func current() throws -> ActivationExpectation {
        let store = try ServerStore.load(paths: paths)
        return ServerCommands.currentActivationState(paths: paths, store: store)
    }

    private func storedActiveId() throws -> String? {
        try ServerStore.load(paths: paths)["activeId"]?.stringValue
    }

    func testCurrentStateReadsEveryField() throws {
        let c = try current()
        XCTAssertEqual(c.activeServerId, "a")
        XCTAssertEqual(c.preferredServerId, "a")
        XCTAssertTrue(c.desiredStateOn)
        XCTAssertFalse(c.captivePauseActive)
        XCTAssertTrue(c.failoverEnabled)
        XCTAssertEqual(c.settingsGeneration, 0)
        try AtomicFile.writeText("off\n", to: paths.desiredStatePath, mode: 0o644)
        try AtomicFile.writeText("tok", to: paths.pauseTokenFile, mode: 0o600)
        try AtomicFile.writeText("{\"enabled\": false, \"failback\": true, \"generation\": 1}\n", to: paths.failoverSettingsPath, mode: 0o644)
        let after = try current()
        XCTAssertFalse(after.desiredStateOn)
        XCTAssertTrue(after.captivePauseActive)
        XCTAssertFalse(after.failoverEnabled)
        XCTAssertEqual(after.settingsGeneration, 1)
        try AtomicFile.writeText("{\"enabled\": true, \"failback\": true, \"generation\": 2}\n", to: paths.failoverSettingsPath, mode: 0o644)
        XCTAssertEqual(try current().settingsGeneration, 2, "off -> on is still a change")
    }

    func testEveryFieldMismatchMakesTheActivationStaleAndChangesNothing() throws {
        let base = try current()
        var cases: [(String, ActivationExpectation)] = []
        var m = base; m.activeServerId = "b"; cases.append(("active", m))
        m = base; m.preferredServerId = "b"; cases.append(("preferred", m))
        m = base; m.desiredStateOn = false; cases.append(("desired", m))
        m = base; m.captivePauseActive = true; cases.append(("pause", m))
        m = base; m.failoverEnabled = false; cases.append(("enabled", m))
        m = base; m.settingsGeneration += 1; cases.append(("generation", m))
        for (name, expect) in cases {
            let out = ServerCommands.activateServer(rawInput: try request(expect), fromStdin: true, paths: paths,
                                                    runner: BoundedProcess(), pollIntervalSec: 0)
            XCTAssertEqual(out.exitCode, ServerCommands.staleActivationExitCode, name)
            XCTAssertEqual(out.payload["status"]?.stringValue, "stale", name)
            XCTAssertEqual(try storedActiveId(), "a", "\(name): the stale request must not switch anything")
        }
    }

    func testExpectationIsRejectedForManualOrigin() throws {
        let out = ServerCommands.activateServer(rawInput: try request(try current(), origin: "user"), fromStdin: true,
                                                paths: paths, runner: BoundedProcess(), pollIntervalSec: 0)
        XCTAssertTrue(out.isError)
        XCTAssertNotEqual(out.exitCode, ServerCommands.staleActivationExitCode)
    }

    func testRequestWithoutExpectationStillParses() throws {
        let plain = try ServerCommands.parseActivationRequestFull(rawInput: #"{"id":"b","origin":"failover"}"#, fromStdin: true)
        XCTAssertNil(plain.expect)
        XCTAssertEqual(plain.origin, "failover")
        let withExpect = try ServerCommands.parseActivationRequestFull(rawInput: try request(try current()), fromStdin: true)
        XCTAssertEqual(withExpect.expect, try current())
    }
}
