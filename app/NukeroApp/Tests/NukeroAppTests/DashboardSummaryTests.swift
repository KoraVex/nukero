import XCTest
import NukeroSchema
@testable import NukeroApp

final class DashboardSummaryTests: XCTestCase {
    private func item(_ id: Int, _ status: AuditStatus, _ details: String = "ok", key: String? = nil) -> AuditTestItem {
        AuditTestItem(id: id, name: "\(id). Check", passed: status == .pass, status: status, details: details, detailsKey: key)
    }

    private func report(_ items: [AuditTestItem]) -> AuditReport {
        AuditReport(passed: false, total: items.count,
                    passedCount: items.filter { $0.status == .pass }.count,
                    degradedCount: items.filter { $0.status == .degraded }.count,
                    unknownCount: items.filter { $0.status == .unknown }.count,
                    failedCount: items.filter { $0.status == .fail }.count, tests: items)
    }

    func testDigestTreatsWaitingAsCalmAndFailureAsProblem() {
        let digest = AuditPresentation.digest(for: report([
            item(1, .pass), item(6, .pass), item(7, .unknown, "x", key: "ipv6-unavailable"),
            item(5, .pass), item(8, .fail),
            item(4, .pass), item(11, .unknown, "reference IP unknown"), item(12, .pass),
            item(2, .degraded),
        ]))
        let byGroup = Dictionary(uniqueKeysWithValues: digest.map { ($0.group, $0) })

        XCTAssertEqual(byGroup[.killSwitch]?.status, .passed)
        XCTAssertEqual(byGroup[.killSwitch]?.applicable, 2, "a check not needed in this network is not counted")
        XCTAssertEqual(byGroup[.dns]?.status, .failed)
        XCTAssertEqual(byGroup[.exit]?.status, .waiting)
        XCTAssertEqual(byGroup[.exit]?.waiting, 1)
        XCTAssertEqual(byGroup[.exit]?.passed, 2)
        XCTAssertEqual(byGroup[.isolation]?.status, .warning)
        XCTAssertEqual(digest.map(\.group), AuditGroup.allCases, "groups keep the Diagnostics order")
    }

    func testSummaryKeepsVerdictAndGroupsBetweenLaunches() throws {
        let suite = "DashboardSummaryTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        let audit = report([item(1, .pass), item(11, .unknown, "reference IP unknown")])
        let summary = AuditSummary(date: Date(timeIntervalSince1970: 1_800_000_000), passed: false, passedCount: 1, total: 2,
                                   verdict: AuditPresentation.verdict(for: audit), groups: AuditPresentation.digest(for: audit))
        summary.save(defaults)
        XCTAssertEqual(AuditSummary.load(defaults), summary)
        XCTAssertEqual(AuditSummary.load(defaults)?.verdict, .clean)
    }

    func testSummarySavedByOlderVersionStillLoads() throws {
        let suite = "DashboardSummaryTests-\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }

        defaults.set(["at": 1_800_000_000.0, "passed": false, "passedCount": 15, "total": 16], forKey: "lastAuditSummary")
        let loaded = try XCTUnwrap(AuditSummary.load(defaults))
        XCTAssertEqual(loaded.passedCount, 15)
        XCTAssertNil(loaded.verdict)
        XCTAssertNil(loaded.groups)
    }

    func testRulesDigestCountsOnlyEnabledBypassAndBlockRules() {
        var rules = UserRules.empty
        rules.apps = [
            AppRule(name: "A", bundlePath: "/Applications/A.app", action: .direct),
            AppRule(name: "B", bundlePath: "/Applications/B.app", action: .block),
            AppRule(name: "C", bundlePath: "/Applications/C.app", action: .direct, enabled: false),
            AppRule(name: "D", bundlePath: "/Applications/D.app", action: .proxy),
        ]
        rules.domains = [DomainRule(domain: "example.com", action: .block), DomainRule(domain: "example.org", action: .direct)]
        rules.presets.blockAds = true

        let digest = RulesDigest(rules)
        XCTAssertEqual(digest.appsDirect, 1)
        XCTAssertEqual(digest.appsBlocked, 1)
        XCTAssertEqual(digest.sitesDirect, 1)
        XCTAssertEqual(digest.sitesBlocked, 1)
        XCTAssertEqual(digest.presets.count, 2)

        var none = UserRules.empty
        none.presets.ruDirect = false
        XCTAssertTrue(RulesDigest(none).isEmpty)
    }

    func testSubscriptionDigestFollowsTheActiveServer() {
        let info = SubscriptionUserInfo(upload: 10, download: 30, total: 100, expire: 1_900_000_000)
        let subs = [SubscriptionInfo(id: "s1", name: "Provider", urlHost: "example.com", updatedAt: 0, userInfo: info)]
        let active = ServerProfile(id: "a", name: "A", protocol: "vless", host: "203.0.113.1", port: 443,
                                   transport: "tcp", security: "reality", isActive: true, subscriptionId: "s1")
        let manual = ServerProfile(id: "b", name: "B", protocol: "vless", host: "203.0.113.2", port: 443,
                                   transport: "tcp", security: "reality", isActive: true)

        let digest = SubscriptionDigest(servers: [active], subscriptions: subs)
        XCTAssertEqual(digest?.name, "Provider")
        XCTAssertEqual(digest?.ratio ?? 0, 0.4, accuracy: 0.001)
        XCTAssertEqual(digest?.daysLeft(now: Date(timeIntervalSince1970: 1_900_000_000 - 3 * 86_400)), 3)
        XCTAssertNil(SubscriptionDigest(servers: [manual], subscriptions: subs), "a manual server shows no subscription card")
    }
}
