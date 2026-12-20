import CoreRuntime
import Foundation
import NukeroSchema
@testable import ServerCore
import StateCore
import XCTest

/// `ServerActivator.rollbackActivation` must report every step that failed instead of swallowing it,
/// and the result must tell "restored" from "protection is recovering".
final class ActivationRollbackTests: XCTestCase {
    private final class ScriptedRunner: CommandRunner, @unchecked Sendable {
        var failWhen: (String, [String]) -> Bool = { _, _ in false }
        func run(_ path: String, _ args: [String], timeout: TimeInterval) -> CommandOutput {
            failWhen(path, args)
                ? CommandOutput(status: 1, stdout: "", stderr: "boom")
                : CommandOutput(status: 0, stdout: "", stderr: "")
        }
    }

    private var tmp: URL!
    private var paths: NukeroPaths!
    private let old = Data("old".utf8)

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("rollback-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        paths = NukeroPaths.under(root: tmp.path)
        try FileManager.default.createDirectory(atPath: paths.etcDir, withIntermediateDirectories: true)
        for p in [paths.xrayConfPath, paths.awgConfPath, paths.singboxConfPath, paths.pfEgressFile] {
            try Data("new".utf8).write(to: URL(fileURLWithPath: p))
        }
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: tmp) }

    private func snapshot(restarted: Bool = true) -> ServerActivator.RollbackSnapshot {
        .init(prevXrayData: old, prevAWGData: old, prevSBData: old, prevEgressData: old,
              prevActiveId: "a", prevEngine: .xray, daemonsRestarted: restarted)
    }

    private func rollback(_ snap: ServerActivator.RollbackSnapshot, runner: ScriptedRunner = ScriptedRunner()) -> [String] {
        ServerActivator.rollbackActivation(snap, store: ["servers": .array([]), "activeId": .string("b")],
                                           storePath: nil, paths: paths, runner: runner)
    }

    /// Replaces a file by a non-empty directory so that atomically writing it fails.
    private func block(_ path: String) throws {
        try FileManager.default.removeItem(atPath: path)
        try FileManager.default.createDirectory(atPath: path, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: URL(fileURLWithPath: path + "/keep"))
    }

    func testCleanRollbackRestoresEverythingAndReportsNoFailure() throws {
        XCTAssertEqual(rollback(snapshot()), [])
        for p in [paths.xrayConfPath, paths.awgConfPath, paths.singboxConfPath, paths.pfEgressFile] {
            XCTAssertEqual(FileManager.default.contents(atPath: p), old, p)
        }
        XCTAssertEqual(try ServerStore.load(paths: paths)["activeId"]?.stringValue, "a")
        XCTAssertEqual(ServerActivator.rollbackOutcome(failedSteps: []), .restored)
    }

    func testEachFailingStepIsReportedAndTheOthersStillRun() throws {
        struct Case { let step: String; let setup: (ActivationRollbackTests) throws -> Void; let fail: ((String, [String]) -> Bool)? }
        let cases: [Case] = [
            .init(step: "xray.json", setup: { try $0.block($0.paths.xrayConfPath) }, fail: nil),
            .init(step: "awg.json", setup: { try $0.block($0.paths.awgConfPath) }, fail: nil),
            .init(step: "sing-box.json", setup: { try $0.block($0.paths.singboxConfPath) }, fail: nil),
            .init(step: "pf egress file", setup: { try $0.block($0.paths.pfEgressFile) }, fail: nil),
            .init(step: "pf egress load", setup: { _ in }, fail: { path, _ in path == "/sbin/pfctl" }),
            .init(step: "engine restart", setup: { _ in },
                  fail: { path, args in path == "/bin/launchctl" && args.contains("system/com.nukero.xray") && args.first == "kickstart" }),
            .init(step: "sing-box restart", setup: { _ in },
                  fail: { path, args in path == "/bin/launchctl" && args.contains("system/com.nukero.singbox") && args.first == "kickstart" }),
        ]
        for c in cases {
            try setUpWithError()   // fresh files for every case
            try c.setup(self)
            let runner = ScriptedRunner()
            if let fail = c.fail { runner.failWhen = fail }
            let failed = rollback(snapshot(), runner: runner)
            XCTAssertEqual(failed, [c.step], "exactly the failing step must be reported (\(c.step)): \(failed)")
            XCTAssertEqual(ServerActivator.rollbackOutcome(failedSteps: failed), .recovering(failedSteps: [c.step]))
            // steps after the failure still ran: the store points back at the previous server
            XCTAssertEqual(try ServerStore.load(paths: paths)["activeId"]?.stringValue, "a", c.step)
        }
    }

    func testStoreFailureIsReported() throws {
        let storeDir = tmp.appendingPathComponent("store-as-dir").path
        try FileManager.default.createDirectory(atPath: storeDir, withIntermediateDirectories: true)
        try Data("x".utf8).write(to: URL(fileURLWithPath: storeDir + "/keep"))
        let failed = ServerActivator.rollbackActivation(
            snapshot(), store: ["servers": .array([]), "activeId": .string("b")],
            storePath: storeDir, paths: paths, runner: ScriptedRunner())
        XCTAssertEqual(failed, ["server store"])
    }

    func testDaemonsAreNotRestartedWhenTheyWereNeverTouched() {
        let runner = ScriptedRunner()
        runner.failWhen = { path, _ in path == "/bin/launchctl" }   // would fail if called
        XCTAssertEqual(rollback(snapshot(restarted: false), runner: runner), [])
    }

    func testMessagesSeparateRestoredFromRecovering() {
        let restored = ServerActivator.rollbackMessage(base: "Daemons failed health check", outcome: .restored)
        XCTAssertTrue(restored.contains("Rollback successfully performed"))
        let recovering = ServerActivator.rollbackMessage(
            base: "Daemons failed health check", outcome: .recovering(failedSteps: ["engine restart", "pf egress load"]))
        XCTAssertFalse(recovering.contains("successfully performed"))
        XCTAssertTrue(recovering.contains("engine restart"))
        XCTAssertTrue(recovering.lowercased().contains("recovering"))
    }
}
