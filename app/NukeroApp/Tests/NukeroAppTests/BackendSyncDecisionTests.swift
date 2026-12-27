import XCTest
@testable import NukeroApp

/// When the app offers to install the backend bundled inside it (Touch ID card on the dashboard).
final class BackendSyncDecisionTests: XCTestCase {
    private let old = "70569bf03e00" + String(repeating: "a", count: 52)
    private let release = "ca30ec8b6399" + String(repeating: "b", count: 52)
    private let workspaceAhead = "1234567890ab" + String(repeating: "c", count: 52)

    private func needed(installed: String, bundled: String, dev: Bool, workspace: String?) -> Bool {
        GitHubReleaseUpdater.bundledBackendSyncNeeded(
            installedHash: installed, bundledHash: bundled, devRepoActive: dev, workspaceHash: workspace)
    }

    func testWithoutRepoOffersAnyDifferentBundle() {
        XCTAssertTrue(needed(installed: old, bundled: release, dev: false, workspace: nil))
        XCTAssertFalse(needed(installed: release, bundled: release, dev: false, workspace: nil))
    }

    /// The case that went unnoticed: app updated from the GitHub release of the checked-out commit,
    /// components still old. The bundle is exactly the repository's backend, so it is offered.
    func testWithRepoOffersBundleMatchingRepository() {
        XCTAssertTrue(needed(installed: old, bundled: release, dev: true, workspace: String(release.prefix(12))))
        XCTAssertTrue(needed(installed: old, bundled: release.uppercased(), dev: true, workspace: String(release.prefix(12))))
    }

    /// update.sh installed a newer backend from the repository: offering the older bundle would downgrade.
    func testWithRepoNeverOffersBundleThatDiffersFromRepository() {
        XCTAssertFalse(needed(installed: workspaceAhead, bundled: release, dev: true, workspace: String(workspaceAhead.prefix(12))))
        XCTAssertFalse(needed(installed: old, bundled: release, dev: true, workspace: String(workspaceAhead.prefix(12))))
    }

    func testWithRepoWaitsForTheCheck() {
        XCTAssertFalse(needed(installed: old, bundled: release, dev: true, workspace: nil))
        XCTAssertFalse(needed(installed: old, bundled: release, dev: true, workspace: "ca30"), "too short to identify a build")
    }

    func testEmptyBundledHashNeverOffers() {
        XCTAssertFalse(needed(installed: old, bundled: "", dev: false, workspace: nil))
    }
}

extension BackendSyncDecisionTests {
    func testNativePayloadForSetupAndSync() throws {
        let fm = FileManager.default
        let resources = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let root = resources.appendingPathComponent("backend")
        defer { try? fm.removeItem(at: resources) }
        try fm.createDirectory(at: resources, withIntermediateDirectories: true)
        let marker = root.appendingPathComponent("backend.sha256")
        for path in BackendPayload.required {
            let file = root.appendingPathComponent(path)
            try fm.createDirectory(at: file.deletingLastPathComponent(), withIntermediateDirectories: true)
            try Data(release.utf8).write(to: file)
            try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
        }
        func invalid() -> String? { BackendPayload.invalidComponent(resources: resources) }
        XCTAssertNil(invalid())
        for path in BackendPayload.required {
            let file = root.appendingPathComponent(path)
            let saved = resources.appendingPathComponent("saved")
            try fm.moveItem(at: file, to: saved)
            XCTAssertEqual(invalid(), path)
            try fm.createSymbolicLink(at: file, withDestinationURL: saved)
            XCTAssertEqual(invalid(), path)
            try fm.removeItem(at: file)
            try fm.moveItem(at: saved, to: file)
            if BackendPayload.executables.contains(path) {
                try fm.setAttributes([.posixPermissions: 0o644], ofItemAtPath: file.path)
                XCTAssertEqual(invalid(), path)
                try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: file.path)
            }
        }
        XCTAssertNil(invalid())
        try Data(String(repeating: "g", count: 64).utf8).write(to: marker)
        XCTAssertEqual(invalid(), "backend.sha256")
    }
}

extension BackendSyncDecisionTests {
    /// Exercise the exact elevated shell as an ordinary user against an inert signed fixture.
    func testProtectedCopyRejectsSubstitution() throws {
        let fm = FileManager.default
        let dir = fm.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        let app = dir.appendingPathComponent("Fake App.app")
        let mac = app.appendingPathComponent("Contents/MacOS")
        let backend = app.appendingPathComponent("Contents/Resources/backend")
        defer { try? fm.removeItem(at: dir) }
        try fm.createDirectory(at: mac, withIntermediateDirectories: true)
        try fm.createDirectory(at: backend, withIntermediateDirectories: true)
        let source = dir.appendingPathComponent("main.c")
        try Data("int main(void) { return 0; }".utf8).write(to: source)
        XCTAssertEqual(try run("/usr/bin/clang", [source.path, "-o", mac.appendingPathComponent("Fixture").path]).0, 0)
        let plist = ["CFBundleIdentifier": "com.example.fixture", "CFBundleExecutable": "Fixture", "CFBundlePackageType": "APPL"]
        try PropertyListEncoder().encode(plist).write(to: app.appendingPathComponent("Contents/Info.plist"))
        let installer = backend.appendingPathComponent("install.sh")
        let script = "if /usr/bin/xattr \"$0\" | grep -qx com.apple.quarantine; then exit 44; fi\nexit 42\n"
        try Data(script.utf8).write(to: installer)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: installer.path)

        func run(_ exe: String, _ args: [String]) throws -> (Int32, String) {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: exe)
            proc.arguments = args
            let pipe = Pipe()
            proc.standardError = pipe
            try proc.run()
            let data = pipe.fileHandleForReading.readDataToEndOfFile()
            proc.waitUntilExit()
            return (proc.terminationStatus, String(decoding: data, as: UTF8.self))
        }
        let sign = ["--force", "--sign", "-", app.path]
        XCTAssertEqual(try run("/usr/bin/codesign", sign).0, 0)
        let details = try run("/usr/bin/codesign", ["-dvvv", app.path]).1
        let hash = try XCTUnwrap(details.split(separator: "\n").first { $0.hasPrefix("CDHash=") }).dropFirst(7)
        let args = ["-c", GitHubReleaseUpdater.stageBackend, "test", app.path, "cdhash H\"\(hash)\"", "install.sh"]
        // As after a browser download approved with «Open Anyway».
        XCTAssertEqual(try run("/usr/bin/xattr", ["-wr", "com.apple.quarantine", "01c3;65a00000;Safari;", app.path]).0, 0)
        XCTAssertTrue(try run("/bin/bash", ["-c", "xattr \"$1\" >&2", "test", installer.path]).1.contains("com.apple.quarantine"))
        let accepted = try run("/bin/bash", args)
        XCTAssertEqual(accepted.0, 42, accepted.1)
        try Data("exit 43\n".utf8).write(to: installer)
        XCTAssertEqual(try run("/usr/bin/codesign", sign).0, 0)
        let refused = try run("/bin/bash", args)
        XCTAssertNotEqual(refused.0, 0)
        XCTAssertNotEqual(refused.0, 43)
    }
}
