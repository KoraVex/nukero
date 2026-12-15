import CoreRuntime
import Foundation
import StateCore
import NukeroSchema
import XCTest

/// One rule for "a captive pause is in effect" shared by netwatch and the CLI's `expect` check.
final class PauseInEffectTests: XCTestCase {
    private var tmp: URL!
    private var paths: NukeroPaths!
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("pause-eff-\(UUID().uuidString)")
        paths = NukeroPaths.under(root: tmp.path)
        try FileManager.default.createDirectory(atPath: paths.runDir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: tmp) }

    private func until(_ ts: Int) throws {
        try "\(ts)\n".write(toFile: paths.pauseUntilFile, atomically: true, encoding: .utf8)
    }

    func testNoFilesMeansNoPause() {
        XCTAssertFalse(PauseStateStore.isPauseInEffect(paths: paths, now: now))
    }

    func testTokenAloneIsAPause() throws {
        try "tok".write(toFile: paths.pauseTokenFile, atomically: true, encoding: .utf8)
        XCTAssertTrue(PauseStateStore.isPauseInEffect(paths: paths, now: now))
    }

    func testFuturePauseUntilIsAPauseAndPastIsNot() throws {
        try until(Int(now.timeIntervalSince1970) + 60)
        XCTAssertTrue(PauseStateStore.isPauseInEffect(paths: paths, now: now))
        try until(Int(now.timeIntervalSince1970) - 60)
        XCTAssertFalse(PauseStateStore.isPauseInEffect(paths: paths, now: now), "an expired pause_until is not in effect")
        // ...whereas the older helper only asks whether the file holds a positive value (documented difference)
        XCTAssertTrue(PauseStateStore.isCaptivePauseActive(paths: paths))
    }

    func testGarbagePauseUntilIsNotAPause() throws {
        try "soon".write(toFile: paths.pauseUntilFile, atomically: true, encoding: .utf8)
        XCTAssertFalse(PauseStateStore.isPauseInEffect(paths: paths, now: now))
    }
}
