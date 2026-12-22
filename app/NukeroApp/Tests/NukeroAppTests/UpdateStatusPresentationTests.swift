import XCTest
@testable import NukeroApp

final class UpdateStatusPresentationTests: XCTestCase {

    /// UI text is pinned to Russian (the source language) so the machine's language never matters.
    override class func setUp() {
        super.setUp()
        L10n.overrideForTesting("ru")
    }
    private func checkResult(updateAvailable: Bool, fetchFailed: Bool?, head: String = "abc1234", ahead: Int = 0) -> UpdateCheckResult {
        UpdateCheckResult(
            updateAvailable: updateAvailable, backendUpdateNeeded: false, frontendUpdateNeeded: updateAvailable,
            remoteAheadCount: ahead, localDirty: false, headCommit: head,
            installedBackendHash: "", currentBackendHash: "", installedFrontendHash: "", currentFrontendHash: "",
            fetchFailed: fetchFailed
        )
    }

    func testUpdateNoticePriorityAndVisibility() {
        let release = GitHubReleaseInfo(tagName: "v9.1.0", name: nil, body: nil, htmlUrl: "https://example.com", publishedAt: nil, assets: [])
        XCTAssertEqual(UpdateNotice.resolve(status: .updateAvailable(release), backend: true, local: true, busy: false), .release("9.1.0"))
        XCTAssertNil(UpdateNotice.resolve(status: .updateAvailable(release), backend: true, local: true, busy: true))
        XCTAssertEqual(UpdateNotice.resolve(status: .restartRequired(runningVersion: "1", installedVersion: "2"), backend: true, local: true, busy: false), .restart("2"))
        XCTAssertEqual(UpdateNotice.resolve(status: .idle, backend: true, local: true, busy: false), .components)
        XCTAssertEqual(UpdateNotice.resolve(status: .idle, backend: false, local: true, busy: false), .local)
        XCTAssertNil(UpdateNotice.resolve(status: .checking, backend: false, local: false, busy: false))
    }

    func testGitHubCheckingShowsProgressInsteadOfLine() {
        XCTAssertNil(UpdateStatusPresentation.gitHubRelease(.idle))
        XCTAssertNil(UpdateStatusPresentation.gitHubRelease(.checking))
    }

    func testGitHubUpdateAvailableUsesCleanVersionAndAccent() {
        let release = GitHubReleaseInfo(
            tagName: "v9.1.0", name: nil, body: nil, htmlUrl: "https://example.com", publishedAt: nil, assets: []
        )
        let line = UpdateStatusPresentation.gitHubRelease(.updateAvailable(release))
        XCTAssertEqual(line?.tone, .accent)
        XCTAssertEqual(line?.title, "Доступен новый релиз Nukero v9.1.0")
        XCTAssertEqual(line?.isQuiet, false)
    }

    func testGitHubRestartRequiredNamesBothVersions() {
        let line = UpdateStatusPresentation.gitHubRelease(.restartRequired(runningVersion: "3.2.1", installedVersion: "3.2.2"))
        XCTAssertEqual(line?.tone, .warning)
        XCTAssertEqual(line?.title.contains("3.2.2"), true)
        XCTAssertEqual(line?.subtitle?.contains("3.2.1"), true)
    }

    func testGitHubNoCompatibleBuildNamesThisMacsArchive() {
        let line = UpdateStatusPresentation.gitHubRelease(.noCompatibleBuild(latestVersion: "9.0.0"))
        XCTAssertEqual(line?.tone, .warning)
        XCTAssertEqual(line?.subtitle?.contains(GitHubReleaseInfo.zipAssetName()), true)
    }

    func testGitHubErrorIsQuietLineWithRawMessage() {
        let line = UpdateStatusPresentation.gitHubRelease(.error("HTTP 503"))
        XCTAssertEqual(line?.title, "HTTP 503")
        XCTAssertNil(line?.subtitle)
        XCTAssertEqual(line?.isQuiet, true)
    }

    func testLocalRepoUpdateWinsOverFetchFailure() {
        let line = UpdateStatusPresentation.localRepo(checkResult(updateAvailable: true, fetchFailed: true, ahead: 3))
        XCTAssertEqual(line.tone, .accent)
        XCTAssertEqual(line.title, "Доступно локальное обновление")
        XCTAssertEqual(line.subtitle, "Ветка HEAD abc1234 • новых коммитов: 3")
    }

    func testLocalRepoFetchFailureIsWarning() {
        let line = UpdateStatusPresentation.localRepo(checkResult(updateAvailable: false, fetchFailed: true, head: ""))
        XCTAssertEqual(line.tone, .warning)
        XCTAssertEqual(line.subtitle, "Ветка HEAD — • новых коммитов: 0")
    }

    func testLocalRepoWithoutCheckIsUpToDateWithoutSubtitle() {
        let line = UpdateStatusPresentation.localRepo(nil)
        XCTAssertEqual(line.tone, .protected)
        XCTAssertNil(line.subtitle)
    }
}
