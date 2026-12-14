import XCTest
@testable import VPNGuardApp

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
