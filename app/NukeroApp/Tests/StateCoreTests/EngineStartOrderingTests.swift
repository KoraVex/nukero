import CoreRuntime
import Foundation
import NukeroSchema
import StateCore
import XCTest

final class EngineStartOrderingTests: XCTestCase {
    private final class Runner: CommandRunner, @unchecked Sendable {
        var calls: [[String]] = []
        var failures: [String: CommandOutput] = [:]
        func run(_ path: String, _ args: [String], timeout: TimeInterval) -> CommandOutput {
            if args.first == "bootout" { Thread.sleep(forTimeInterval: 0.01) }
            calls.append(args)
            return failures[args.joined(separator: " ")] ?? CommandOutput(status: 0, stdout: "")
        }
    }

    private let paths = NukeroPaths.under(root: NSTemporaryDirectory() + UUID().uuidString)
    private let previous = "system/com.nukero.awg"
    private let selected = "system/com.nukero.xray"

    func testAlwaysDisablesBeforeStartEvenWithoutPID() {
        let runner = Runner()
        for _ in 0..<2 {
            runner.calls = []
            XCTAssertTrue(UpstreamEngineRegistry.startEngine(.xray, paths: paths, runner: runner).ok)
            XCTAssertEqual(Array(runner.calls.prefix(3)), [["disable", previous], ["bootout", previous], ["enable", selected]])
        }
    }

    func testServiceAlreadyAbsent() {
        let runner = Runner()
        runner.failures["bootout " + previous] = CommandOutput(status: 3, stdout: "")
        runner.failures["print " + previous] = CommandOutput(status: 113, stdout: "", stderr: "Could not find service")
        XCTAssertTrue(UpstreamEngineRegistry.startEngine(.xray, paths: paths, runner: runner).ok)
        XCTAssertTrue(runner.calls.contains(["print", previous]))
    }

    func testUncertainStopNeverEnablesNextEngine() {
        for step in ["disable", "bootout"] {
            for timedOut in [true, false] {
                let runner = Runner()
                runner.failures[step + " " + previous] = CommandOutput(status: 1, stdout: "", timedOut: timedOut)
                runner.failures["print " + previous] = CommandOutput(status: 1, stdout: "", stderr: "permission denied")
                XCTAssertFalse(UpstreamEngineRegistry.startEngine(.xray, paths: paths, runner: runner).ok)
                XCTAssertFalse(runner.calls.contains(["enable", selected]))
            }
        }
    }

    func testFailedEnableNeverStarts() {
        let runner = Runner()
        runner.failures["enable " + selected] = CommandOutput(status: 1, stdout: "")
        XCTAssertFalse(UpstreamEngineRegistry.startEngine(.xray, paths: paths, runner: runner).ok)
        XCTAssertFalse(runner.calls.contains { ["kickstart", "bootstrap"].contains($0.first ?? "") })
    }
}
