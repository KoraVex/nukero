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

    // MARK: - Backup order

    private func writeRaw(_ text: String) throws {
        let dir = (paths.failoverSettingsPath as NSString).deletingLastPathComponent
        try FileManager.default.createDirectory(atPath: dir, withIntermediateDirectories: true)
        try text.write(toFile: paths.failoverSettingsPath, atomically: true, encoding: .utf8)
    }

    func testBackupsDefaultToAutomaticOrderAndNoExclusions() throws {
        XCTAssertNil(FailoverSettings.readOrder(paths: paths))
        XCTAssertEqual(FailoverSettings.readExcluded(paths: paths), [])
        try writeRaw("{\"enabled\": true, \"failback\": false, \"generation\": 4}\n")
        XCTAssertNil(FailoverSettings.readOrder(paths: paths), "a file from before the setting is automatic")
        XCTAssertEqual(FailoverSettings.readExcluded(paths: paths), [])
        let block = FailoverSettings.statusBlock(paths: paths)
        XCTAssertEqual(block["order"], .null)
        XCTAssertEqual(block["excluded"], .array([]))
    }

    func testWriteBackupsRoundTripsKeepsFlagsAndBumpsGeneration() throws {
        try FailoverSettings.writeEnabled(false, paths: paths)
        try FailoverSettings.writeFailback(false, paths: paths)
        XCTAssertEqual(FailoverSettings.readGeneration(paths: paths), 2)

        try FailoverSettings.writeBackups(order: ["b", "a"], excluded: ["c"], paths: paths)
        XCTAssertEqual(FailoverSettings.readOrder(paths: paths), ["b", "a"])
        XCTAssertEqual(FailoverSettings.readExcluded(paths: paths), ["c"])
        XCTAssertFalse(FailoverSettings.readEnabled(paths: paths))
        XCTAssertFalse(FailoverSettings.readFailback(paths: paths))
        XCTAssertEqual(FailoverSettings.readGeneration(paths: paths), 3)

        var st = stat()
        XCTAssertEqual(lstat(paths.failoverSettingsPath, &st), 0)
        XCTAssertEqual(st.st_mode & 0o7777, 0o644)

        let block = FailoverSettings.statusBlock(paths: paths)
        XCTAssertEqual(block["order"], .array([.string("b"), .string("a")]))
        XCTAssertEqual(block["excluded"], .array([.string("c")]))

        try FailoverSettings.writeBackups(order: nil, excluded: [], paths: paths)
        XCTAssertNil(FailoverSettings.readOrder(paths: paths), "null returns to the automatic order")
        XCTAssertEqual(FailoverSettings.readExcluded(paths: paths), [])
        XCTAssertEqual(FailoverSettings.readGeneration(paths: paths), 4)
    }

    func testOtherWritersPreserveBackups() throws {
        try FailoverSettings.writeBackups(order: ["x", "y"], excluded: ["z"], paths: paths)
        try FailoverSettings.writeEnabled(false, paths: paths)
        try FailoverSettings.writeFailback(false, paths: paths)
        XCTAssertEqual(FailoverSettings.readOrder(paths: paths), ["x", "y"])
        XCTAssertEqual(FailoverSettings.readExcluded(paths: paths), ["z"])

        try FailoverSettings.writeBackups(order: [], excluded: [], paths: paths)
        try FailoverSettings.writeEnabled(true, paths: paths)
        XCTAssertEqual(FailoverSettings.readOrder(paths: paths), [], "an explicit empty order is not turned into null")
    }

    func testBackupReadersAreTolerant() throws {
        let long = String(repeating: "a", count: FailoverSettings.backupsMaxIdLength + 1)
        try writeRaw("{\"order\": [\"a\", 1, null, \"\", \"\(long)\", \"b\", \"a\", {\"id\": \"c\"}], \"excluded\": \"a\"}")
        XCTAssertEqual(FailoverSettings.readOrder(paths: paths), ["a", "b"])
        XCTAssertEqual(FailoverSettings.readExcluded(paths: paths), [], "a non-array is ignored")

        let many = (0..<300).map { "\"s\($0)\"" }.joined(separator: ",")
        try writeRaw("{\"order\": \"auto\", \"excluded\": [\(many)]}")
        XCTAssertNil(FailoverSettings.readOrder(paths: paths), "a non-array order is automatic")
        let excluded = FailoverSettings.readExcluded(paths: paths)
        XCTAssertEqual(excluded.count, FailoverSettings.backupsMaxIds)
        XCTAssertEqual(excluded.first, "s0")

        try writeRaw("not json")
        XCTAssertNil(FailoverSettings.readOrder(paths: paths))
        XCTAssertEqual(FailoverSettings.readExcluded(paths: paths), [])
    }

    func testBackupsRequestParsing() throws {
        let known: Set<String> = ["a", "b", "c"]
        var req = try FailoverSettings.parseBackupsRequest("{\"order\": [\"b\", \"a\", \"b\"], \"excluded\": [\"c\"]}", knownIds: known)
        XCTAssertEqual(req.order, ["b", "a"], "duplicates keep the first position")
        XCTAssertEqual(req.excluded, ["c"])

        req = try FailoverSettings.parseBackupsRequest("{\"order\": null}", knownIds: known)
        XCTAssertNil(req.order)
        XCTAssertEqual(req.excluded, [])
        req = try FailoverSettings.parseBackupsRequest("{}", knownIds: known)
        XCTAssertNil(req.order)

        func rejects(_ raw: String, _ expected: FailoverSettings.BackupsRequestError, file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertThrowsError(try FailoverSettings.parseBackupsRequest(raw, knownIds: known), file: file, line: line) {
                XCTAssertEqual($0 as? FailoverSettings.BackupsRequestError, expected, file: file, line: line)
            }
        }
        rejects("[\"a\"]", .invalidJSON)
        rejects("nope", .invalidJSON)
        rejects("{\"order\": \"a\"}", .invalidField("order"))
        rejects("{\"order\": [1]}", .invalidField("order"))
        rejects("{\"excluded\": null}", .invalidField("excluded"))
        rejects("{\"excluded\": [\"\"]}", .invalidId("excluded"))
        let long = String(repeating: "x", count: FailoverSettings.backupsMaxIdLength + 1)
        rejects("{\"order\": [\"\(long)\"]}", .invalidId("order"))
        let many = (0...FailoverSettings.backupsMaxIds).map { _ in "\"a\"" }.joined(separator: ",")
        rejects("{\"excluded\": [\(many)]}", .tooManyIds("excluded"))
        rejects("{\"order\": [\"a\", \"zz\"], \"excluded\": [\"secret-ish\"]}", .unknownServer("zz"))
        XCTAssertEqual(FailoverSettings.BackupsRequestError.unknownServer("zz").description, "Unknown server id: zz")
    }
}
