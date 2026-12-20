import XCTest
import CryptoKit
@testable import NukeroApp

final class UpdateTransactionTests: XCTestCase {
    func testMissingDigestDisqualifiesRelease() {
        let zip = GitHubReleaseInfo.zipAssetName()
        let release = GitHubReleaseInfo(tagName: "v2.0.0", name: nil, body: nil, htmlUrl: "https://example.com",
            publishedAt: nil, assets: [zip, zip + ".sig"].map {
                GitHubReleaseAsset(name: $0, browserDownloadUrl: "https://example.com/\($0)", size: 12)
            })
        XCTAssertEqual(GitHubReleaseUpdater.resolveStatus(release: release, running: "1.5.0", installed: "1.5.0"),
                       .noCompatibleBuild(latestVersion: "2.0.0"))
    }
}

extension UpdateTransactionTests {
    func testChecksumRequiresMatchingFileAndHTTP200() {
        let bytes = Data("zip".utf8)
        let hash = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
        let digest = Data("\(hash)  app.zip\n".utf8)
        func valid(_ checksum: Data, _ code: Int = 200, _ data: Data = bytes) -> Bool {
            let response = HTTPURLResponse(url: URL(string: "https://example.com")!, statusCode: code,
                                           httpVersion: nil, headerFields: nil)!
            return GitHubReleaseUpdater.validChecksum(data: data, checksum: checksum, response: response, name: "app.zip")
        }
        XCTAssertTrue(valid(digest))
        XCTAssertFalse(valid(digest, 404))
        XCTAssertFalse(valid(digest, 200, Data()))
        XCTAssertFalse(valid(Data([255])))
        XCTAssertFalse(valid(Data()))
        XCTAssertFalse(valid(Data("\(hash) other".utf8)))
    }

    private func exercise(_ body: (UpdateTransaction, UUID) throws -> Void) throws {
        let fm = FileManager.default
        let root = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? fm.removeItem(at: root) }
        let tx = UpdateTransaction(root: root)
        let stage = root.appendingPathComponent(".Nukero.app.staging.\(UUID())")
        for path in [tx.target, stage] { try fm.createDirectory(at: path, withIntermediateDirectories: true) }
        try Data().write(to: tx.target.appendingPathComponent("old"))
        try body(tx, tx.prepare(stage: stage))
    }

    func testFailureAndTimeoutRestoreOldBundle() throws {
        for opened in [false, true] {
            try exercise { tx, id in
                var calls = 0
                XCTAssertFalse(tx.monitor(id: id, parent: .max, attempts: 0) { _ in calls += 1; return opened })
                XCTAssertEqual(calls, 2)
                XCTAssertTrue(FileManager.default.fileExists(atPath: tx.target.appendingPathComponent("old").path))
                XCTAssertFalse(FileManager.default.fileExists(atPath: tx.folder.path))
            }
        }
    }

    func testKeepsBackupUntilCompatible() throws {
        try exercise { tx, id in
            XCTAssertThrowsError(try tx.install(id: UUID()))
            try tx.install(id: id)
            XCTAssertThrowsError(try tx.install(id: id))
            try tx.acknowledge(id: id, compatible: false)
            XCTAssertThrowsError(try tx.rollback(id: id))
            XCTAssertTrue(FileManager.default.fileExists(atPath: tx.alternate.appendingPathComponent("old").path))
            try tx.acknowledge(id: id, compatible: true)
            XCTAssertFalse(FileManager.default.fileExists(atPath: tx.folder.path))
        }
    }

    func testRefusesRedirectedStage() throws {
        try exercise { tx, id in
            try FileManager.default.removeItem(at: tx.alternate)
            try FileManager.default.createSymbolicLink(at: tx.alternate, withDestinationURL: tx.target)
            XCTAssertThrowsError(try tx.install(id: id))
            XCTAssertTrue(FileManager.default.fileExists(atPath: tx.target.appendingPathComponent("old").path))
        }
    }
}

extension UpdateTransactionTests {
    func testInterruptedBeforeStagingDoesNotBlockNextUpdate() throws {
        try exercise { tx, id in
            try FileManager.default.removeItem(at: tx.alternate)
            try tx.rollback(id: id)
            XCTAssertFalse(FileManager.default.fileExists(atPath: tx.folder.path))
            XCTAssertTrue(FileManager.default.fileExists(atPath: tx.target.appendingPathComponent("old").path))
        }
    }
}
