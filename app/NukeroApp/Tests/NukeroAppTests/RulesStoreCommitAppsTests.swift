import Foundation
import XCTest
@testable import NukeroApp
import NukeroSchema

/// The Apps tab applies each change at once; that must never push domain edits still waiting for
/// «Применить» on the Sites tab, and a failed apply must show what is really applied.
@MainActor
final class RulesStoreCommitAppsTests: XCTestCase {
    private final class RecordingExecutor: CLIExecuting, @unchecked Sendable {
        var sent: [UserRules] = []
        var fail = false

        func execute(arguments: [String], stdinData: Data?, timeout: TimeInterval) async -> CLIResult {
            if arguments == ["rules", "apply", "--stdin"], let stdinData,
               let rules = try? JSONDecoder().decode(UserRules.self, from: stdinData) {
                sent.append(rules)
            }
            return fail ? CLIResult(exitCode: 1, stdout: "", stderr: "boom") : CLIResult(exitCode: 0, stdout: "", stderr: "")
        }
    }

    private func makeStore(_ executor: RecordingExecutor) -> RulesStore {
        let store = RulesStore(service: NukeroService(executor: executor), onToast: { _, _ in }, onRefreshStatus: {})
        var applied = UserRules.empty
        applied.apps = [AppRule(id: "a", name: "Mail", bundlePath: "/Applications/Mail.app", action: .proxy)]
        applied.domains = [DomainRule(id: "d1", domain: "example.com", action: .direct)]
        store.lastAppliedRules = applied
        store.rules = applied
        // A domain edit that the owner has not applied yet.
        store.rules.domains.append(DomainRule(id: "d2", domain: "pending.example.com", action: .block))
        store.hasUnappliedChanges = true
        return store
    }

    func testCommitAppsSendsOnlyTheAppChange() async {
        let executor = RecordingExecutor()
        let store = makeStore(executor)
        var apps = store.rules.apps
        apps[0].action = .direct

        let ok = await store.commitApps(apps)

        XCTAssertTrue(ok)
        XCTAssertEqual(executor.sent.count, 1)
        XCTAssertEqual(executor.sent.first?.apps.first?.action, .direct)
        XCTAssertEqual(executor.sent.first?.domains.map(\.domain), ["example.com"], "pending domain edit must not be applied")
        XCTAssertEqual(store.lastAppliedRules.apps.first?.action, .direct)
        XCTAssertTrue(store.hasUnappliedChanges, "the domain edit is still pending")
        XCTAssertEqual(store.rules.domains.count, 2)
    }

    func testFailedCommitRestoresAppliedApps() async {
        let executor = RecordingExecutor()
        executor.fail = true
        let store = makeStore(executor)
        var apps = store.rules.apps
        apps[0].action = .block

        let ok = await store.commitApps(apps)

        XCTAssertFalse(ok)
        XCTAssertEqual(store.rules.apps.first?.action, .proxy)
        XCTAssertEqual(store.lastAppliedRules.apps.first?.action, .proxy)
    }
}
