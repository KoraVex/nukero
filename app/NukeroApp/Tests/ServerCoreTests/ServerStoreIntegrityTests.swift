import BypassProbeCore
import CoreRuntime
import Foundation
import NukeroSchema
@testable import ServerCore
import XCTest

private struct LocalStoreProbe: BypassProbing {
    func resolveHostIPv4(_ host: String) -> [String] { ["203.0.113.10"] }
    func physicalDefaultInterface() -> String? { nil }
}

final class ServerStoreIntegrityTests: XCTestCase {
    private let probe = LocalStoreProbe()
    func testInvalidStoreNeverBecomesAnImportTarget() throws {
        for legacy in [true, false] {
            let root = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
            defer { try? FileManager.default.removeItem(at: root) }
            let paths = NukeroPaths.under(root: root.path)
            let uri = "vless://11111111-1111-4111-8111-111111111111@203.0.113.10:443?security=tls#Test"
            let server = try VlessURIParser.parse(uri, prober: probe)
            if legacy {
                let xray = try XCTUnwrap(server["xrayConfig"])
                try AtomicFile.write(try xray.encodeData(), to: paths.xrayConfPath, mode: 0o600)
            }
            let file = URL(fileURLWithPath: paths.serversFilePath)
            XCTAssertEqual(try ServerStore.load(paths: paths)["servers"], .array([]))
            XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
            try ServerStore.migrate(paths: paths, prober: probe)
            XCTAssertEqual(try ServerStore.load(paths: paths)["servers"]?.arrayValue?.count, legacy ? 1 : 0)
            try FileManager.default.removeItem(at: file)
            try FileManager.default.createSymbolicLink(at: file, withDestinationURL: root)
            XCTAssertThrowsError(try ServerStore.load(paths: paths))
            XCTAssertThrowsError(try ServerStore.migrate(paths: paths, prober: probe))
            try FileManager.default.removeItem(at: file)
            for raw in ["{", "{}", #"{"servers":false}"#, #"{"servers":[{}]}"#, #"{"servers":[],"subscriptions":{}}"#] {
                try AtomicFile.writeText(raw, to: file.path, mode: 0o600)
                XCTAssertThrowsError(try ServerStore.load(paths: paths))
                let result = ServerCommands.importServer(rawInput: uri, paths: paths, prober: probe)
                XCTAssertNotEqual(result.exitCode, 0)
                XCTAssertEqual(try Data(contentsOf: file), Data(raw.utf8))
            }
            let empty = #"{"servers":[],"activeId":""}"#
            try AtomicFile.writeText(empty, to: file.path, mode: 0o600)
            try ServerStore.migrate(paths: paths, prober: probe)
            let store = try ServerStore.load(paths: paths)
            XCTAssertEqual(store["servers"], .array([]))
            XCTAssertEqual(try Data(contentsOf: file), Data(empty.utf8))
        }
    }
}
