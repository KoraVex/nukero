import Foundation
import XCTest
@testable import NukeroApp
import NukeroSchema

/// Apps and Sites both apply at once through one queue: each page sends only its own section, a change
/// made during an apply goes out next with the newest values, and nothing overwrites the other page.
@MainActor
final class RulesStoreCommitSectionsTests: XCTestCase {
    private final class RecordingExecutor: CLIExecuting, @unchecked Sendable {
        let recorded = LockedValue<[UserRules]>([])
        var sent: [UserRules] { recorded.value }
        var delayNanoseconds: UInt64 = 0

        func execute(arguments: [String], stdinData: Data?, timeout: TimeInterval) async -> CLIResult {
            if arguments == ["rules", "apply", "--stdin"], let stdinData,
               let rules = try? JSONDecoder().decode(UserRules.self, from: stdinData) {
                recorded.value.append(rules)
                if delayNanoseconds > 0 { try? await Task.sleep(nanoseconds: delayNanoseconds) }
            }
            return CLIResult(exitCode: 0, stdout: "", stderr: "")
        }
    }

    private func makeStore(_ executor: RecordingExecutor) -> RulesStore {
        let store = RulesStore(service: NukeroService(executor: executor), onToast: { _, _ in }, onRefreshStatus: {})
        var applied = UserRules.empty
        applied.apps = [AppRule(id: "a", name: "Mail", bundlePath: "/Applications/Mail.app", action: .proxy)]
        applied.domains = [DomainRule(id: "d1", domain: "example.com", action: .direct)]
        store.lastAppliedRules = applied
        store.rules = applied
        return store
    }

    func testSectionsTogetherCoverEveryField() {
        let base = UserRules.empty
        var other = base
        other.apps = [AppRule(id: "a", name: "Mail", bundlePath: "/Applications/Mail.app", action: .block)]
        other.domains = [DomainRule(id: "d", domain: "example.org", action: .block)]
        other.ipRules = [IPRule(id: "i", cidr: "203.0.113.0/24", action: .direct)]
        other.presets.blockAds.toggle()
        other.presets.ruDirect.toggle()
        other.dns.remote.preset = RemoteDNSPreset.quad9.rawValue
        other.dns.direct.preset = DirectDNSPreset.cloudflare.rawValue
        XCTAssertNotEqual(base, other)

        var copied = base
        for section in RulesSection.allCases { section.copy(from: other, into: &copied) }
        XCTAssertEqual(copied, other, "a field outside both sections would never be applied")
    }

    func testSitesCommitLeavesPendingAppEditAlone() async {
        let executor = RecordingExecutor()
        let store = makeStore(executor)
        store.rules.apps[0].action = .block  // not applied yet
        var next = store.rules
        next.domains.append(DomainRule(id: "d2", domain: "example.net", action: .block))
        next.presets.blockQuic.toggle()

        let ok = await store.commit(next, sections: [.sites])

        XCTAssertTrue(ok)
        XCTAssertEqual(executor.sent.count, 1)
        XCTAssertEqual(executor.sent[0].apps.first?.action, .proxy, "the app edit must not ride along")
        XCTAssertEqual(executor.sent[0].domains.map(\.domain), ["example.com", "example.net"])
        XCTAssertEqual(executor.sent[0].presets.blockQuic, next.presets.blockQuic)
        XCTAssertEqual(store.lastAppliedRules.domains.count, 2)
        XCTAssertTrue(store.hasUnappliedChanges)
    }

    func testChangeDuringApplyIsSentNextWithoutLosingTheFirst() async {
        let executor = RecordingExecutor()
        executor.delayNanoseconds = 150_000_000
        let store = makeStore(executor)

        var sites = store.rules
        sites.domains.append(DomainRule(id: "d2", domain: "example.net", action: .block))
        let first = Task { await store.commit(sites, sections: [.sites]) }
        while executor.sent.isEmpty { await Task.yield() }

        XCTAssertTrue(store.isApplyingSites)
        let queued = Task {
            await store.commitApps([AppRule(id: "a", name: "Mail", bundlePath: "/Applications/Mail.app", action: .direct)])
        }
        let queuedOK = await queued.value
        XCTAssertTrue(queuedOK)

        let ok = await first.value

        XCTAssertTrue(ok)
        XCTAssertEqual(executor.sent.count, 2)
        let last = executor.sent[1]
        XCTAssertEqual(last.apps.first?.action, .direct)
        XCTAssertEqual(last.domains.map(\.domain), ["example.com", "example.net"], "the site change must survive the app apply")
        XCTAssertEqual(store.lastAppliedRules, store.rules)
        XCTAssertFalse(store.hasUnappliedChanges)
        XCTAssertFalse(store.isApplyingApps)
        XCTAssertFalse(store.isApplyingSites)
    }

    func testQueuedFailureIsReportedOnlyToTheAffectedCaller() async {
        let gate = AsyncGate()
        let cli = ClosureCLIExecutor { _, data, _ in
            let snapshot = data.flatMap { try? JSONDecoder().decode(UserRules.self, from: $0) }
            if snapshot?.apps.isEmpty == true {
                await gate.wait()
                return CLIResult(exitCode: 0, stdout: "", stderr: "")
            }
            return CLIResult(exitCode: 1, stdout: "", stderr: "failed")
        }
        let store = RulesStore(service: NukeroService(executor: cli), onToast: { _, _ in }, onRefreshStatus: {})
        let first = Task { await store.commit(.empty, sections: [.sites]) }
        await gate.waitUntilArrived()
        let second = Task {
            await store.commitApps([AppRule(id: "a", name: "Mail", bundlePath: "/Applications/Mail.app", action: .direct)])
        }
        while !store.isApplyingApps { await Task.yield() }
        await gate.open()
        let firstResult = await first.value
        let secondResult = await second.value
        XCTAssertTrue(firstResult)
        XCTAssertFalse(secondResult)
        XCTAssertTrue(store.rules.apps.isEmpty)
    }

    func testThreeRapidChangesUndoToLastAppliedBatchAndCannotReplay() async throws {
        let gate = AsyncGate()
        let sends = LockedCounter()
        let cli = ClosureCLIExecutor { _, _, _ in
            sends.increment()
            if sends.value == 1 { await gate.wait() }
            return CLIResult(exitCode: 0, stdout: "", stderr: "")
        }
        let store = RulesStore(service: NukeroService(executor: cli), onToast: { _, _ in }, onRefreshStatus: {})
        func edit(_ id: String) async -> RuleUndoOffer? {
            var next = store.rules
            next.domains = [DomainRule(id: id, domain: id + ".example.com", action: .direct)]
            return await store.commitWithUndo(next, sections: [.sites], text: id)
        }
        let first = Task { await edit("a") }
        await gate.waitUntilArrived()
        let second = Task { await edit("b") }
        while store.rules.domains.first?.id != "b" { await Task.yield() }
        let third = Task { await edit("c") }
        while store.rules.domains.first?.id != "c" { await Task.yield() }
        await gate.open()
        let (old, superseded, newest) = await (first.value, second.value, third.value)
        XCTAssertNil(old)
        XCTAssertNil(superseded)
        let offer = try XCTUnwrap(newest)
        XCTAssertEqual(sends.value, 2)
        XCTAssertEqual(store.lastAppliedRules.domains.first?.id, "c")
        await store.commitApps([AppRule(id: "a", name: "Mail", bundlePath: "/Applications/Mail.app", action: .block)])
        XCTAssertTrue(store.canUndo(offer))
        let applied = await store.undo(offer)
        XCTAssertTrue(applied)
        XCTAssertEqual(store.lastAppliedRules.domains.first?.id, "a")
        XCTAssertEqual(store.lastAppliedRules.apps.first?.action, .block)
        let stale = await store.undo(offer)
        XCTAssertFalse(stale)
        XCTAssertEqual(sends.value, 4)
    }

    func testParseDomainListCleansLinksAndSplitsLists() {
        let parsed = RulesStore.parseDomainList(
            "https://www.Example.com/watch?v=1, example.org\nexample.org; not-a-site user@mail.example.net:8080/inbox .ru"
        )
        XCTAssertEqual(parsed, ["example.com", "example.org", "mail.example.net", ".ru"])
        XCTAssertEqual(RulesStore.parseDomainList("  "), [])
        XCTAssertEqual(RulesStore.parseDomainList("203.0.113.5"), [], "IP addresses belong to IP rules")
    }
}
