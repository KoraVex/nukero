import CoreRuntime
import Foundation
import NetWatchCore
import NukeroSchema
import XCTest

final class FailoverSettingsTests: XCTestCase {
    private var tmpDir: URL!
    private var paths: NukeroPaths!

    override func setUpWithError() throws {
        tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nukero-failover-settings-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        paths = NukeroPaths.under(root: tmpDir.path)
    }

    func testEveryWriteBumpsTheGenerationAndKeepsTheFlags() throws {
        XCTAssertEqual(FailoverSettings.readGeneration(paths: paths), 0)
        try FailoverSettings.writeEnabled(false, paths: paths)
        XCTAssertEqual(FailoverSettings.readGeneration(paths: paths), 1)
        try FailoverSettings.writeEnabled(true, paths: paths)          // off -> on is a change too
        XCTAssertEqual(FailoverSettings.readGeneration(paths: paths), 2)
        try FailoverSettings.writeFailback(false, paths: paths)
        XCTAssertEqual(FailoverSettings.readGeneration(paths: paths), 3)
        XCTAssertTrue(FailoverSettings.readEnabled(paths: paths))
        XCTAssertFalse(FailoverSettings.readFailback(paths: paths))
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpDir)
    }

    func testMissingFileDefaultsToEnabled() {
        XCTAssertTrue(FailoverSettings.readEnabled(paths: paths))
    }

    func testMalformedFileFallsBackToDefault() throws {
        let dir = (paths.failoverSettingsPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        for content in ["not json", "[]", "{\"enabled\": \"no\"}", "{\"enabled\": 0}"] {
            try content.write(toFile: paths.failoverSettingsPath, atomically: true, encoding: .utf8)
            XCTAssertTrue(FailoverSettings.readEnabled(paths: paths), "Expected default true for \(content)")
        }
    }

    func testWriteRoundTripsWithMode0644() throws {
        try FailoverSettings.writeEnabled(false, paths: paths)
        XCTAssertFalse(FailoverSettings.readEnabled(paths: paths))

        var st = stat()
        XCTAssertEqual(lstat(paths.failoverSettingsPath, &st), 0)
        XCTAssertEqual(st.st_mode & 0o7777, 0o644)

        try FailoverSettings.writeEnabled(true, paths: paths)
        XCTAssertTrue(FailoverSettings.readEnabled(paths: paths))
    }

    func testAbsentStateIsNil() {
        XCTAssertNil(FailoverSettings.readStateJSON(paths: paths))
    }

    func testKnownKeysPassThroughAndUnexpectedDropped() throws {
        let payload = """
        {
          "phase": "cooldown",
          "updatedAt": 1700000000,
          "lastProbeOk": false,
          "consecutiveFailures": 4,
          "cooldownUntil": 1700000120,
          "activeServerId": "a",
          "preferredServerId": "b",
          "lastSwitch": {"reason": "failover", "at": 1699999990, "fromServerId": "b", "toServerId": "a"},
          "unexpected": "dropped"
        }
        """
        try FailoverSettings.publishState(Data(payload.utf8), paths: paths)
        let state = FailoverSettings.readStateJSON(paths: paths)
        XCTAssertEqual(state?["phase"]?.stringValue, "cooldown")
        XCTAssertEqual(state?["consecutiveFailures"]?.intValue, 4)
        XCTAssertEqual(state?["lastProbeOk"]?.boolValue, false)
        XCTAssertEqual(state?["lastSwitch"]?["toServerId"]?.stringValue, "a")
        XCTAssertNil(state?["unexpected"])
        // Explicit null for absent known keys
        XCTAssertEqual(state?["latencyMs"], .null)
    }

    func testWrongTypesAreNulledAndInvalidPhaseBecomesIdle() throws {
        let payload = """
        {
          "phase": "exploded",
          "updatedAt": "yesterday",
          "latencyMs": true,
          "lastProbeOk": "yes",
          "lastSwitch": {"reason": "magic", "at": 1}
        }
        """
        try FailoverSettings.publishState(Data(payload.utf8), paths: paths)
        let state = FailoverSettings.readStateJSON(paths: paths)
        XCTAssertEqual(state?["phase"]?.stringValue, "idle")
        XCTAssertEqual(state?["updatedAt"], .null)
        XCTAssertEqual(state?["latencyMs"], .null)
        XCTAssertEqual(state?["lastProbeOk"], .null)
        XCTAssertEqual(state?["lastSwitch"], .null)
    }

    func testOversizedOrNonObjectStateIsIgnored() throws {
        let oversized = "{" + String(repeating: " ", count: FailoverSettings.stateMaxBytes + 10) + "}"
        try FailoverSettings.publishState(Data(oversized.utf8), paths: paths)
        XCTAssertNil(FailoverSettings.readStateJSON(paths: paths))

        try FailoverSettings.publishState(Data("[1, 2]".utf8), paths: paths)
        XCTAssertNil(FailoverSettings.readStateJSON(paths: paths))
    }

    func testFailbackDefaultsOnAndBothFlagsSurviveEachOthersWrites() throws {
        XCTAssertTrue(FailoverSettings.readFailback(paths: paths), "a missing file keeps automatic failback")
        // A file from before the failback setting carries only `enabled`.
        let dir = (paths.failoverSettingsPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try "{\"enabled\": false}\n".write(toFile: paths.failoverSettingsPath, atomically: true, encoding: .utf8)
        XCTAssertTrue(FailoverSettings.readFailback(paths: paths))

        try FailoverSettings.writeFailback(false, paths: paths)
        XCTAssertFalse(FailoverSettings.readFailback(paths: paths))
        XCTAssertFalse(FailoverSettings.readEnabled(paths: paths), "writing failback keeps enabled")

        try FailoverSettings.writeEnabled(true, paths: paths)
        XCTAssertTrue(FailoverSettings.readEnabled(paths: paths))
        XCTAssertFalse(FailoverSettings.readFailback(paths: paths), "writing enabled keeps failback")

        var st = stat()
        XCTAssertEqual(lstat(paths.failoverSettingsPath, &st), 0)
        XCTAssertEqual(st.st_mode & 0o7777, 0o644)
        XCTAssertEqual(FailoverSettings.statusBlock(paths: paths)["failback"]?.boolValue, false)
    }

    func testStatusBlockCombinesSettingAndState() throws {
        try FailoverSettings.writeEnabled(false, paths: paths)
        try FailoverSettings.publishState(Data("{\"phase\": \"healthy\", \"lastProbeOk\": true}".utf8), paths: paths)
        let block = FailoverSettings.statusBlock(paths: paths)
        XCTAssertEqual(block["enabled"]?.boolValue, false)
        XCTAssertEqual(block["state"]?["phase"]?.stringValue, "healthy")
    }
}
