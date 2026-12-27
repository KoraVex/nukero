import XCTest
import CryptoKit
@testable import NukeroApp

extension NukeroAppTests {
    func testGitHubReleaseSemanticVersionComparisonAndDecoding() throws {
        XCTAssertEqual(GitHubReleaseUpdater.compareSemanticVersions("3.1.0", "3.0.0"), 1)
        XCTAssertEqual(GitHubReleaseUpdater.compareSemanticVersions("3.0.0", "3.0.0"), 0)
        XCTAssertEqual(GitHubReleaseUpdater.compareSemanticVersions("3.0.10", "3.0.2"), 1)
        XCTAssertEqual(GitHubReleaseUpdater.compareSemanticVersions("2.9.9", "3.0.0"), -1)

        // Pre-release SemVer 2.0.0 precedence: 3.1.0-beta.1 < 3.1.0
        XCTAssertEqual(GitHubReleaseUpdater.compareSemanticVersions("3.1.0-beta.1", "3.1.0"), -1)
        XCTAssertEqual(GitHubReleaseUpdater.compareSemanticVersions("3.1.0", "3.1.0-beta.1"), 1)
        XCTAssertEqual(GitHubReleaseUpdater.compareSemanticVersions("3.1.0-alpha.1", "3.1.0-beta.1"), -1)
        XCTAssertEqual(GitHubReleaseUpdater.compareSemanticVersions("3.1.0-beta.2", "3.1.0-beta.10"), -1)
        XCTAssertEqual(GitHubReleaseUpdater.compareSemanticVersions("3.1.0-alpha", "3.1.0-alpha.1"), -1)
        XCTAssertEqual(GitHubReleaseUpdater.compareSemanticVersions("3.1.0-beta.1", "3.0.9"), 1)
        XCTAssertEqual(GitHubReleaseUpdater.compareSemanticVersions("v3.1.0+build.42", "3.1.0"), 0)

        let json = """
        {
          "tag_name": "v3.1.0",
          "name": "Nukero v3.1.0",
          "html_url": "https://github.com/KoraVex/nukero/releases/tag/v3.1.0",
          "assets": [
            { "name": "Nukero-macos-arm64.zip", "browser_download_url": "https://example.com/app.zip", "size": 5200000 },
            { "name": "Nukero-macos-arm64.zip.sha256", "browser_download_url": "https://example.com/app.zip.sha256", "size": 90 }
          ]
        }
        """
        let release = try JSONDecoder().decode(GitHubReleaseInfo.self, from: Data(json.utf8))
        XCTAssertEqual(release.cleanVersion, "3.1.0")
        XCTAssertEqual(release.zipAsset?.name, "Nukero-macos-arm64.zip")
        XCTAssertEqual(release.sha256Asset?.name, "Nukero-macos-arm64.zip.sha256")

        // Verify Ed25519 signature helper
        let priv = Curve25519.Signing.PrivateKey()
        let pubB64 = priv.publicKey.rawRepresentation.base64EncodedString()
        let payload = Data("Nukero release archive".utf8)
        let sig = try priv.signature(for: payload).base64EncodedString()
        XCTAssertTrue(GitHubReleaseUpdater.verifyEd25519Signature(data: payload, signatureBase64: sig, publicKeyBase64: pubB64))
        XCTAssertFalse(GitHubReleaseUpdater.verifyEd25519Signature(data: Data("tampered".utf8), signatureBase64: sig, publicKeyBase64: pubB64))
    }

    func testReleaseSignatureAcceptsAnyTrustedKeyAndRejectsOthers() throws {
        let primary = Curve25519.Signing.PrivateKey()
        let backup = Curve25519.Signing.PrivateKey()
        let stranger = Curve25519.Signing.PrivateKey()
        let trusted = [primary, backup].map { $0.publicKey.rawRepresentation.base64EncodedString() }
        let payload = Data("Nukero release archive".utf8)

        let signedByBackup = try backup.signature(for: payload).base64EncodedString()
        XCTAssertTrue(GitHubReleaseUpdater.verifyReleaseSignature(data: payload, signatureBase64: signedByBackup, trustedKeysBase64: trusted))
        XCTAssertFalse(GitHubReleaseUpdater.verifyReleaseSignature(data: Data("tampered".utf8), signatureBase64: signedByBackup, trustedKeysBase64: trusted))

        let signedByStranger = try stranger.signature(for: payload).base64EncodedString()
        XCTAssertFalse(GitHubReleaseUpdater.verifyReleaseSignature(data: payload, signatureBase64: signedByStranger, trustedKeysBase64: trusted))
        XCTAssertFalse(GitHubReleaseUpdater.verifyReleaseSignature(data: payload, signatureBase64: signedByBackup, trustedKeysBase64: []))

        // Every shipped key must be a valid 32-byte Ed25519 key and distinct from the others.
        let shipped = GitHubReleaseUpdater.trustedPublicKeysBase64
        XCTAssertFalse(shipped.isEmpty)
        XCTAssertEqual(Set(shipped).count, shipped.count)
        for key in shipped {
            let raw = try XCTUnwrap(Data(base64Encoded: key))
            XCTAssertNoThrow(try Curve25519.Signing.PublicKey(rawRepresentation: raw))
        }
    }

    func testUserFacingReleaseNotesStripsBoilerplateAndGeneratedTail() {
        let body = """
        ### Добавлено
        - Поддержка **установки в 1 команду**.
        - Лендинг на GitHub Pages.

        ### Установка (macOS 14+, Apple Silicon)
        1. Скачайте архив.

        ### Встроенные компоненты
        sing-box 1.14.4

        ## What's Changed
        * fix by @dev

        **Full Changelog**: https://github.com/KoraVex/nukero/compare/v4.0.0...v4.0.1
        """
        let extracted = GitHubReleaseInfo.extractUserFacingReleaseNotes(from: body)
        XCTAssertEqual(
            extracted,
            "### Добавлено\n- Поддержка **установки в 1 команду**.\n- Лендинг на GitHub Pages."
        )

        let generatedOnly = """
        ## What's Changed
        * chore: bump

        **Full Changelog**: https://example.com
        """
        XCTAssertNil(GitHubReleaseInfo.extractUserFacingReleaseNotes(from: generatedOnly))

        let longBody = String(repeating: "a", count: 2500)
        let truncated = GitHubReleaseInfo.extractUserFacingReleaseNotes(from: longBody, maxLength: 100)
        XCTAssertNotNil(truncated)
        XCTAssertLessThanOrEqual(truncated!.count, 100)
        XCTAssertTrue(truncated!.hasSuffix("…"))
    }

    func testReleaseAssetSelectionIsArchitectureExact() {
        let arm = GitHubReleaseInfo.zipAssetName(arch: "arm64")
        XCTAssertEqual(arm, "Nukero-macos-arm64.zip")
        func asset(_ name: String) -> GitHubReleaseAsset {
            GitHubReleaseAsset(name: name, browserDownloadUrl: "https://example.com/\(name)", size: 1)
        }
        let foreignOnly = GitHubReleaseInfo(
            tagName: "v9.0.0", name: nil, body: nil, htmlUrl: "https://example.com", publishedAt: nil,
            assets: [asset("Nukero-macos-x86_64-other.zip"), asset("Nukero-macos-x86_64-other.zip.sig"), asset("notes.sha256")]
        )
        XCTAssertNil(foreignOnly.zipAsset, "a build for another architecture must never be picked")
        XCTAssertNil(foreignOnly.sigAsset)
        XCTAssertNil(foreignOnly.sha256Asset)

        let native = GitHubReleaseInfo.zipAssetName()
        let matching = GitHubReleaseInfo(
            tagName: "v9.0.0", name: nil, body: nil, htmlUrl: "https://example.com", publishedAt: nil,
            assets: [asset(native), asset(native + ".sha256"), asset(native + ".sig")]
        )
        XCTAssertEqual(matching.zipAsset?.name, native)
        XCTAssertEqual(matching.sigAsset?.name, native + ".sig")
        XCTAssertEqual(matching.sha256Asset?.name, native + ".sha256")
    }

    /// A bundle replaced under the running process (update.sh, manual copy) must never be offered
    /// an older GitHub release: the stale process would otherwise roll the newer bundle back.
    func testReleaseStatusNeverOffersRollbackOverNewerBundleOnDisk() {
        let native = GitHubReleaseInfo.zipAssetName()
        func release(_ tag: String) -> GitHubReleaseInfo {
            GitHubReleaseInfo(
                tagName: tag, name: nil, body: nil, htmlUrl: "https://example.com", publishedAt: nil,
                assets: [native, native + ".sha256", native + ".sig"].map {
                    GitHubReleaseAsset(name: $0, browserDownloadUrl: "https://example.com/\($0)", size: 1)
                }
            )
        }
        // Stale process 3.1.0, bundle on disk 3.2.0, GitHub latest 3.1.1: restart, never "update".
        XCTAssertEqual(
            GitHubReleaseUpdater.resolveStatus(release: release("v3.1.1"), running: "3.1.0", installed: "3.2.0"),
            .restartRequired(runningVersion: "3.1.0", installedVersion: "3.2.0")
        )
        // Even a release newer than both waits for the restart.
        XCTAssertEqual(
            GitHubReleaseUpdater.resolveStatus(release: release("v3.3.0"), running: "3.1.0", installed: "3.2.0"),
            .restartRequired(runningVersion: "3.1.0", installedVersion: "3.2.0")
        )
        XCTAssertEqual(
            GitHubReleaseUpdater.resolveStatus(release: release("v3.2.1"), running: "3.2.0", installed: "3.2.0"),
            .updateAvailable(release("v3.2.1"))
        )
        XCTAssertEqual(
            GitHubReleaseUpdater.resolveStatus(release: release("v3.1.1"), running: "3.2.0", installed: "3.2.0"),
            .upToDate(currentVersion: "3.2.0", latestVersion: "3.1.1")
        )
        XCTAssertEqual(GitHubReleaseUpdater.baselineVersion(running: "3.1.0", installed: "3.2.0"), "3.2.0")
        XCTAssertEqual(GitHubReleaseUpdater.baselineVersion(running: "3.2.0", installed: "3.1.0"), "3.2.0")
        XCTAssertNotNil(
            GitHubReleaseUpdater.rejectReasonForStagedVersion(
                "3.1.1", advertised: "3.1.1",
                current: GitHubReleaseUpdater.baselineVersion(running: "3.1.0", installed: "3.2.0")
            ),
            "the staged-archive guard must compare against the bundle on disk, not the stale process"
        )
    }

    func testStagedReleaseVersionGuardRejectsMismatchAndRollback() {
        XCTAssertNil(GitHubReleaseUpdater.rejectReasonForStagedVersion("3.1.0", advertised: "3.1.0", current: "3.0.1"))
        XCTAssertNotNil(GitHubReleaseUpdater.rejectReasonForStagedVersion(nil, advertised: "3.1.0", current: "3.0.1"))
        XCTAssertNotNil(GitHubReleaseUpdater.rejectReasonForStagedVersion("3.0.0", advertised: "3.1.0", current: "3.0.1"),
                        "an older signed archive served under a newer tag must be rejected")
        XCTAssertNotNil(GitHubReleaseUpdater.rejectReasonForStagedVersion("3.0.1", advertised: "3.0.1", current: "3.0.1"))
        XCTAssertNotNil(GitHubReleaseUpdater.rejectReasonForStagedVersion("3.1.0-beta.1", advertised: "3.1.0-beta.1", current: "3.1.0"))
    }

    func testBackendInstallFailureMessages() {
        XCTAssertTrue(GitHubReleaseUpdater.describeInstallFailure(status: 1, stderr: "execution error: User canceled. (-128)")
            .contains("отменена"))
        let failed = GitHubReleaseUpdater.describeInstallFailure(
            status: 1,
            stderr: "\u{1B}[31m[!] Error: Unsupported sing-box version\u{1B}[0m\n\n"
        )
        XCTAssertTrue(failed.hasSuffix("[!] Error: Unsupported sing-box version"), failed)
        // osascript adds its script offsets and its own exit status, which reads like a launchctl code.
        let wrapped = GitHubReleaseUpdater.describeInstallFailure(
            status: 1,
            stderr: "180:229: execution error: [!] Installation failed: bootstrap com.nukero.netwatch (1)\n"
        )
        XCTAssertTrue(wrapped.hasSuffix(": [!] Installation failed: bootstrap com.nukero.netwatch"), wrapped)
        XCTAssertTrue(GitHubReleaseUpdater.describeInstallFailure(status: 7, stderr: "").contains("код 7"))
    }

    @MainActor
    func testGitHubReleaseReplaceAndRelaunchFailsGracefullyWithoutTerminating() throws {
        let stagedDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("nukero-staged-test-\(UUID().uuidString).app")
        try FileManager.default.createDirectory(at: stagedDir, withIntermediateDirectories: true)

        let updater = GitHubReleaseUpdater.shared
        let previousStage = updater.installStage
        defer { updater.installStage = previousStage }
        updater.installStage = .relaunching

        let ok = updater.replaceAndRelaunch(
            stagedAppPath: stagedDir.path,
            nohupPath: "/nonexistent/nohup-binary",
            terminateOnSuccess: false
        )
        XCTAssertFalse(ok)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagedDir.path), "Staged bundle must be cleaned up on launch failure")
        if case .failed = updater.installStage {
            // expected
        } else {
            XCTFail("Expected installStage to become .failed, got \(updater.installStage)")
        }
    }
}
