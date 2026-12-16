import XCTest
@testable import NukeroApp
import NukeroSchema

final class AppTrafficMatcherTests: XCTestCase {
    private let ledger: [String: Int64] = [
        "Claude": 40, "claude": 8, "Safari / WebKit": 900, "Steam": 300, "tiny": 1,
    ]

    func testBytesMatchNameOrBundleIgnoringCase() {
        let claude = AppRule(name: "Claude", bundlePath: "/Applications/Claude.app")
        XCTAssertEqual(AppTrafficMatcher.bytes(for: claude, in: ledger), 48)

        let renamed = AppRule(name: "Браузер", bundlePath: "/Applications/Safari.app")
        XCTAssertEqual(AppTrafficMatcher.bytes(for: renamed, in: ledger), 900)

        let unseen = AppRule(name: "Mail", bundlePath: "/System/Applications/Mail.app")
        XCTAssertNil(AppTrafficMatcher.bytes(for: unseen, in: ledger))
    }

    func testSuggestionsSkipCoveredAndSmallApps() {
        let rules = [AppRule(name: "Claude", bundlePath: "/Applications/Claude.app")]
        let found = AppTrafficMatcher.suggestions(rules: rules, byApp: ledger, minBytes: 100, limit: 5)
        XCTAssertEqual(found.map(\.name), ["Safari", "Steam"])
        XCTAssertEqual(AppTrafficMatcher.suggestions(rules: rules, byApp: ledger, minBytes: 100, limit: 1).count, 1)
    }
}
