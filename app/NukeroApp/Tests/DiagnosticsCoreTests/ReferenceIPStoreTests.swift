import CoreRuntime
@testable import DiagnosticsCore
import Foundation
import BypassProbeCore
import NukeroSchema
import XCTest

final class ReferenceIPStoreTests: XCTestCase {
    private var tmp: URL!
    private var paths: NukeroPaths!
    private let sig = "en0|192.168.1.1|192.168.1.50"

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("refip-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        paths = NukeroPaths.under(root: tmp.path)
        try FileManager.default.createDirectory(atPath: paths.runDir, withIntermediateDirectories: true)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: tmp) }

    func testValidationAcceptsOnlyPublicIPv4() {
        XCTAssertEqual(ReferenceIPStore.validatedPublicIPv4(" 203.0.113.7\n"), "203.0.113.7")
        for bad in ["", "abc", "2001:db8::7", "10.0.0.1", "192.168.1.1", "172.20.10.1", "127.0.0.1",
                    "169.254.1.1", "0.0.0.0", "224.0.0.1", "999.1.1.1", "<html>"] {
            XCTAssertNil(ReferenceIPStore.validatedPublicIPv4(bad), bad)
        }
    }

    func testSaveLoadRoundTripWith0600() throws {
        let now = Date()
        try ReferenceIPStore.save(ip: "203.0.113.7", signature: sig, now: now, paths: paths)
        XCTAssertEqual(ReferenceIPStore.load(signature: sig, now: now.addingTimeInterval(60), paths: paths)?.ip, "203.0.113.7")
        let mode = try FileManager.default.attributesOfItem(atPath: paths.referenceIPPath)[.posixPermissions] as? NSNumber
        XCTAssertEqual(mode?.intValue, 0o600)
    }

    func testExpiryNetworkChangeAndMissingSignatureInvalidate() throws {
        let now = Date()
        try ReferenceIPStore.save(ip: "203.0.113.7", signature: sig, now: now, paths: paths)
        XCTAssertNil(ReferenceIPStore.load(signature: sig, now: now.addingTimeInterval(ReferenceIPStore.ttl + 1), paths: paths))
        XCTAssertNil(ReferenceIPStore.load(signature: "en0|172.20.10.1|172.20.10.2", now: now, paths: paths), "network changed")
        XCTAssertNil(ReferenceIPStore.load(signature: nil, now: now, paths: paths), "no network")
        XCTAssertNil(ReferenceIPStore.load(signature: sig, now: now.addingTimeInterval(-10), paths: paths), "clock went back")
    }

    func testSaveRejectsInvalidAddressAndClearRemoves() throws {
        XCTAssertThrowsError(try ReferenceIPStore.save(ip: "192.168.1.5", signature: sig, paths: paths))
        try ReferenceIPStore.save(ip: "203.0.113.7", signature: sig, paths: paths)
        XCTAssertTrue(ReferenceIPStore.clear(paths: paths))
        XCTAssertFalse(FileManager.default.fileExists(atPath: paths.referenceIPPath))
        XCTAssertTrue(ReferenceIPStore.clear(paths: paths))
        try FileManager.default.createDirectory(atPath: paths.referenceIPPath, withIntermediateDirectories: true)
        XCTAssertFalse(ReferenceIPStore.clear(paths: paths))
    }

    func testTamperedFileWithPrivateAddressIsIgnored() throws {
        let rec = #"{"ip":"10.0.0.1","obtainedAt":\#(Date().timeIntervalSince1970),"networkSignature":"\#(sig)"}"#
        try rec.write(toFile: paths.referenceIPPath, atomically: true, encoding: .utf8)
        XCTAssertNil(ReferenceIPStore.load(signature: sig, paths: paths))
    }

    func testEgressResponseParsing() {
        let ok = "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\n203.0.113.7"
        XCTAssertEqual(PhysicalEgressIPFetcher.parseResponse(ok), "203.0.113.7")
        XCTAssertNil(PhysicalEgressIPFetcher.parseResponse("HTTP/1.1 302 Found\r\n\r\n203.0.113.7"))
        XCTAssertNil(PhysicalEgressIPFetcher.parseResponse("HTTP/1.1 200 OK\r\n\r\n<html>error</html>"))
        XCTAssertNil(PhysicalEgressIPFetcher.parseResponse("garbage"))
    }
}
