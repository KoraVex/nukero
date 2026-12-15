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
        let restored = BackupArchive.restoreBackup(
            rawInput: String(decoding: restoreReq, as: UTF8.self),
            paths: paths2,
            prober: MockPhase5Prober()
        )
        XCTAssertFalse(restored.isError, "\(restored.payload)")
        XCTAssertEqual(restored.payload["serverCount"]?.intValue, 1)

        let loaded = ServerStore.load(paths: paths2, persistIfMigrated: false, prober: MockPhase5Prober())
        XCTAssertEqual(loaded["servers"]?.arrayValue?.count, 1)
    }
}
