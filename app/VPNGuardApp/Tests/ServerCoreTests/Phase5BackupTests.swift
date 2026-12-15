import BypassProbeCore
import CoreRuntime
import Foundation
import RoutingCore
import ServerCore
import VPNGuardSchema
import XCTest

private struct MockPhase5Prober: BypassProbing {
    func resolveHostIPv4(_ host: String) -> [String] { ["203.0.113.10"] }
    func physicalDefaultInterface() -> String? { "en0" }
}

/// Succeeds for every command unless `fail` matches; records argv.
private final class Phase5Runner: CommandRunner, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var calls: [[String]] = []
    let fail: ([String]) -> Bool

    init(fail: @escaping ([String]) -> Bool = { _ in false }) {
        self.fail = fail
    }

    func run(_ path: String, _ args: [String], timeout: TimeInterval) -> CommandOutput {
        lock.lock()
        calls.append([path] + args)
        lock.unlock()
        if fail([path] + args) {
            return CommandOutput(status: 1, stdout: "", stderr: "simulated failure")
        }
        return CommandOutput(status: 0, stdout: "", stderr: "")
    }
}

final class Phase5BackupTests: XCTestCase {
    private var tmpDir: URL!
    private var paths: VPNGuardPaths!

    override func setUpWithError() throws {
        tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vpnguard-phase5-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        paths = VPNGuardPaths.under(root: tmpDir.path)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpDir)
    }

    func testEncryptedBackupRoundTripWrongPasswordTamperedTagAndVersion() throws {
        let payload: JSONValue = .object([
            "hello": .string("vpnguard-secret"),
            "count": .int(42),
        ])

        // Weak password rejected
        XCTAssertThrowsError(try BackupArchive.seal(payload: payload, password: "short"))

        // Seal & open round-trip (600,000 PBKDF2-HMAC-SHA256 iterations + AES-256-GCM)
        let archive = try BackupArchive.seal(payload: payload, password: "correct-horse-battery-staple")
        let opened = try BackupArchive.open(archiveString: archive, password: "correct-horse-battery-staple")
        XCTAssertEqual(opened, payload)

        // Wrong password fails authentication
        XCTAssertThrowsError(try BackupArchive.open(archiveString: archive, password: "wrong-horse-battery-staple")) { err in
            XCTAssertEqual(err as? BackupArchive.BackupError, .authenticationFailed)
        }

        // Tampered sealed ciphertext/tag fails authentication
        var env = try XCTUnwrap(JSONValue.parse(string: archive).objectValue)
        let sealedB64 = try XCTUnwrap(env["sealed"]?.stringValue)
        var raw = try XCTUnwrap(Data(base64Encoded: sealedB64))
        raw[raw.count - 1] ^= 0xFF
        env["sealed"] = .string(raw.base64EncodedString())
        let tampered = String(decoding: try JSONValue.object(env).encodeData(), as: UTF8.self)
        XCTAssertThrowsError(try BackupArchive.open(archiveString: tampered, password: "correct-horse-battery-staple")) { err in
            XCTAssertEqual(err as? BackupArchive.BackupError, .authenticationFailed)
        }

        // Unsupported version rejected
        var badVer = try XCTUnwrap(JSONValue.parse(string: archive).objectValue)
        badVer["version"] = .int(99)
        let badVerStr = String(decoding: try JSONValue.object(badVer).encodeData(), as: UTF8.self)
        XCTAssertThrowsError(try BackupArchive.open(archiveString: badVerStr, password: "correct-horse-battery-staple")) { err in
            XCTAssertEqual(err as? BackupArchive.BackupError, .unsupportedVersion(99))
        }
    }

    func testExportAndRestoreBackupEndToEnd() throws {
        let srv = try VlessURIParser.parse(
            "vless://11111111-1111-4111-8111-111111111111@203.0.113.10:443?security=tls&sni=example.com#BackupNode",
            prober: MockPhase5Prober()
        )
        let store: [String: JSONValue] = [
            "servers": .array([.object(srv)]),
            "activeId": srv["id"]!,
            "preferredId": srv["id"]!,
        ]
        try ServerStore.save(store, paths: paths)

        let exp = BackupArchive.exportBackup(
            rawInput: #"{"password":"strong-backup-password-123"}"#,
            paths: paths
        )
        XCTAssertFalse(exp.isError, "\(exp.payload)")
        let archive = try XCTUnwrap(exp.payload["archive"]?.stringValue)

        // Restore into a fresh sandboxed directory
        let tmpDir2 = FileManager.default.temporaryDirectory
            .appendingPathComponent("vpnguard-phase5-restore-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: tmpDir2) }
        try FileManager.default.createDirectory(at: tmpDir2, withIntermediateDirectories: true)
        let paths2 = VPNGuardPaths.under(root: tmpDir2.path)

        let restoreReq = try JSONValue.object([
            "password": .string("strong-backup-password-123"),
            "archive": .string(archive),
        ]).encodeData()
        let runner = Phase5Runner()
        let restored = BackupArchive.restoreBackup(
            rawInput: String(decoding: restoreReq, as: UTF8.self),
            paths: paths2,
            runner: runner,
            prober: MockPhase5Prober()
        )
        XCTAssertFalse(restored.isError, "\(restored.payload)")
        XCTAssertEqual(restored.payload["serverCount"]?.intValue, 1)
        XCTAssertEqual(restored.payload["reactivated"]?.boolValue, true)

        let loaded = ServerStore.load(paths: paths2, persistIfMigrated: false, prober: MockPhase5Prober())
        XCTAssertEqual(loaded["servers"]?.arrayValue?.count, 1)

        // Every Xray profile went through `xray run -test`, and the active server was re-applied:
        // PF egress + sing-box config exist for the restored relay.
        XCTAssertTrue(runner.calls.contains { $0.contains("-test") }, "\(runner.calls)")
        let egress = try String(contentsOfFile: paths2.pfEgressFile, encoding: .utf8)
        XCTAssertTrue(egress.contains("203.0.113.10"), egress)
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths2.singboxConfPath))
    }

    private func sealedRestoreRequest(store: [String: JSONValue], rules: JSONValue? = nil) throws -> String {
        var payload: [String: JSONValue] = ["serverStore": .object(store)]
        if let rules { payload["rules"] = rules }
        let archive = try BackupArchive.seal(payload: .object(payload), password: "strong-backup-password-123")
        let req = try JSONValue.object([
            "password": .string("strong-backup-password-123"),
            "archive": .string(archive),
        ]).encodeData()
        return String(decoding: req, as: UTF8.self)
    }

    private func vlessProfile() throws -> [String: JSONValue] {
        try VlessURIParser.parse(
            "vless://11111111-1111-4111-8111-111111111111@203.0.113.10:443?security=tls&sni=example.com#Node",
            prober: MockPhase5Prober()
        )
    }

    func testRestoreRejectsTamperedProfiles() throws {
        // Forbidden outbound smuggled next to the proxy outbound.
        var srv = try vlessProfile()
        var xc = try XCTUnwrap(srv["xrayConfig"]?.objectValue)
        var outbounds = xc["outbounds"]?.arrayValue ?? []
        outbounds.append(.object(["tag": .string("lo"), "protocol": .string("loopback")]))
        xc["outbounds"] = .array(outbounds)
        srv["xrayConfig"] = .object(xc)
        var out = BackupArchive.restoreBackup(
            rawInput: try sealedRestoreRequest(store: ["servers": .array([.object(srv)])]),
            paths: paths, runner: Phase5Runner(), prober: MockPhase5Prober()
        )
        XCTAssertTrue(out.isError)
        XCTAssertTrue("\(out.payload)".contains("loopback"), "\(out.payload)")

        // Stored host disagrees with the config the engine would actually dial (PF pinning source).
        var mismatched = try vlessProfile()
        mismatched["host"] = .string("198.51.100.7")
        out = BackupArchive.restoreBackup(
            rawInput: try sealedRestoreRequest(store: ["servers": .array([.object(mismatched)])]),
            paths: paths, runner: Phase5Runner(), prober: MockPhase5Prober()
        )
        XCTAssertTrue(out.isError)
        XCTAssertTrue("\(out.payload)".contains("host/port"), "\(out.payload)")

        // Dangling activeId.
        out = BackupArchive.restoreBackup(
            rawInput: try sealedRestoreRequest(store: ["servers": .array([.object(try vlessProfile())]), "activeId": .string("missing")]),
            paths: paths, runner: Phase5Runner(), prober: MockPhase5Prober()
        )
        XCTAssertTrue(out.isError)

        // `xray run -test` rejection propagates.
        out = BackupArchive.restoreBackup(
            rawInput: try sealedRestoreRequest(store: ["servers": .array([.object(try vlessProfile())])]),
            paths: paths, runner: Phase5Runner(fail: { $0.contains("-test") }), prober: MockPhase5Prober()
        )
        XCTAssertTrue(out.isError)
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.serversFilePath), "nothing may be written on validation failure")
    }

    func testRestoreRollsBackWhenApplyFails() throws {
        let original = try vlessProfile()
        try ServerStore.save(["servers": .array([.object(original)]), "activeId": original["id"]!], paths: paths)
        let before = try Data(contentsOf: URL(fileURLWithPath: paths.serversFilePath))

        let incoming = try vlessProfile()
        let rules: JSONValue = .object(["apps": .array([]), "domains": .array([]), "presets": .object([:])])
        // sing-box check fails -> applyRulesLocked throws -> previous servers.json must come back.
        let out = BackupArchive.restoreBackup(
            rawInput: try sealedRestoreRequest(
                store: ["servers": .array([.object(incoming)]), "activeId": incoming["id"]!],
                rules: rules
            ),
            paths: paths,
            runner: Phase5Runner(fail: { $0.count > 1 && $0[1] == "check" }),
            prober: MockPhase5Prober()
        )
        XCTAssertTrue(out.isError)
        XCTAssertTrue("\(out.payload)".contains("rolled back"), "\(out.payload)")
        let after = try Data(contentsOf: URL(fileURLWithPath: paths.serversFilePath))
        XCTAssertEqual(before, after)
    }
}
