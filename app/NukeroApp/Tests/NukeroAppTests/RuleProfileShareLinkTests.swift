import Foundation
import XCTest
@testable import NukeroApp

final class RuleProfileShareLinkTests: XCTestCase {
    private func sampleRules() -> UserRules {
        UserRules(
            apps: [
                AppRule(name: "Telegram", bundlePath: "/Applications/Telegram.app", action: .direct),
                AppRule(name: "Private", bundlePath: "/Users/someone/Applications/Private.app", action: .proxy),
            ],
            domains: [
                DomainRule(domain: "example.com", action: .direct),
                DomainRule(domain: "ads.example.net", action: .block),
            ],
            ipRules: [IPRule(cidr: "203.0.113.0/24", action: .direct)],
            presets: PresetsConfig(aiServicesProxy: true, ruDirect: false, blockQuic: true, udpProxy: true, blockAds: true),
            dns: .default
        )
    }

    func testRoundTripKeepsRulesAndDropsAppsInUserFolders() throws {
        let rules = sampleRules()
        let encoded = try RuleProfileShareLink.encode(name: "Дом\u{202E}", rules: rules)
        XCTAssertTrue(encoded.link.hasPrefix("nukero://rules?v=1&p="))
        XCTAssertEqual(encoded.omittedApps, 1)
        XCTAssertFalse(encoded.link.contains("someone"))

        let decoded = try RuleProfileShareLink.decode(encoded.link)
        XCTAssertEqual(decoded.name, "Дом", "bidi controls are stripped from the name")
        XCTAssertEqual(decoded.rules.domains.map { [$0.domain, $0.action.rawValue] }, rules.domains.map { [$0.domain, $0.action.rawValue] })
        XCTAssertEqual(decoded.rules.ipRules.map(\.cidr), rules.ipRules.map(\.cidr))
        XCTAssertEqual(decoded.rules.presets, rules.presets)
        XCTAssertEqual(decoded.rules.apps.map(\.bundlePath), ["/Applications/Telegram.app"])
        XCTAssertEqual(decoded.refusedApps, 0)
    }

    func testDisabledRulesSurviveAndMalformedEntriesAreRejected() throws {
        var rules = sampleRules()
        rules.domains[0].enabled = false
        let decoded = try RuleProfileShareLink.decode(try RuleProfileShareLink.encode(name: "x", rules: rules).link)
        XCTAssertEqual(decoded.rules.domains.map(\.enabled), [false, true])

        var payload = RuleProfileShareLink.Payload(name: "x", rules: rules)
        payload.d = [["example.com", "tunnel"]]
        let json = try JSONEncoder().encode(payload)
        let link = "nukero://rules?v=1&p=" + RuleProfileShareLink.base64URL(try XCTUnwrap(RuleProfileShareLink.deflate(json)))
        XCTAssertThrowsError(try RuleProfileShareLink.decode(link)) {
            XCTAssertEqual($0 as? RuleProfileShareLink.ShareError, .corrupted)
        }
    }

    func testTypicalProfileFitsInAQRCode() throws {
        var rules = sampleRules()
        rules.domains = (0..<120).map { DomainRule(domain: "site\($0).example.com", action: .direct) }
        let link = try RuleProfileShareLink.encode(name: "Большой", rules: rules).link
        XCTAssertNotNil(QRCodeGenerator.correctionLevel(for: link), "\(link.utf8.count) bytes")
    }

    func testImportRefusesAppsOutsideApplications() throws {
        // A hand-made link that carries a user-folder app path and a traversal.
        var rules = sampleRules()
        rules.apps.append(AppRule(name: "Trick", bundlePath: "/Applications/../Users/x/Evil.app"))
        let json = try JSONEncoder().encode(RuleProfileShareLink.Payload(name: "x", rules: rules))
        let link = "nukero://rules?v=1&p=" + RuleProfileShareLink.base64URL(try XCTUnwrap(RuleProfileShareLink.deflate(json)))
        let decoded = try RuleProfileShareLink.decode(link)
        XCTAssertEqual(decoded.rules.apps.map(\.name), ["Telegram"])
        XCTAssertEqual(decoded.refusedApps, 2)
    }

    func testDecompressionBombIsCutOff() throws {
        let huge = Data(repeating: 0x20, count: RuleProfileShareLink.maxJSONBytes + 10)
        let compressed = try XCTUnwrap(RuleProfileShareLink.deflate(huge))
        XCTAssertLessThan(compressed.count, 16 * 1024)
        let link = "nukero://rules?v=1&p=" + RuleProfileShareLink.base64URL(compressed)
        XCTAssertThrowsError(try RuleProfileShareLink.decode(link)) { error in
            XCTAssertEqual(error as? RuleProfileShareLink.ShareError, .corrupted)
        }
    }

    func testRejectsForeignVersionsAndGarbage() {
        XCTAssertThrowsError(try RuleProfileShareLink.decode("nukero://rules?v=2&p=AAAA")) {
            XCTAssertEqual($0 as? RuleProfileShareLink.ShareError, .unsupportedVersion)
        }
        XCTAssertThrowsError(try RuleProfileShareLink.decode("nukero://rules?v=1&p=not*base64")) {
            XCTAssertEqual($0 as? RuleProfileShareLink.ShareError, .corrupted)
        }
        XCTAssertThrowsError(try RuleProfileShareLink.decode("nukero://import?url=x")) {
            XCTAssertEqual($0 as? RuleProfileShareLink.ShareError, .notARulesLink)
        }
        let long = "nukero://rules?v=1&p=" + String(repeating: "A", count: RuleProfileShareLink.maxLinkBytes)
        XCTAssertThrowsError(try RuleProfileShareLink.decode(long)) {
            XCTAssertEqual($0 as? RuleProfileShareLink.ShareError, .tooLarge)
        }
    }

    func testDeepLinkRoutesRulesLinksToReview() throws {
        let link = try RuleProfileShareLink.encode(name: "A", rules: sampleRules()).link
        guard case .rules(let parsed)? = DeepLinkParser.parse(try XCTUnwrap(URL(string: link))) else {
            return XCTFail("nukero://rules must become a .rules payload")
        }
        XCTAssertEqual(try RuleProfileShareLink.decode(parsed).name, "A")
    }

    func testDiffListsAddedRemovedAndChanged() {
        let current = sampleRules()
        var proposed = current
        proposed.domains = [
            DomainRule(domain: "example.com", action: .proxy),
            DomainRule(domain: "new.example.org", action: .direct),
        ]
        proposed.presets.blockAds = false
        let diff = RulesDiff.between(current: current, proposed: proposed)
        XCTAssertEqual(diff.addedDomains.count, 1)
        XCTAssertEqual(diff.removedDomains, ["ads.example.net"])
        XCTAssertEqual(diff.changedDomains.count, 1)
        XCTAssertEqual(diff.changedPresets.count, 1)
        XCTAssertFalse(diff.dnsChanged)
        XCTAssertTrue(RulesDiff.between(current: current, proposed: current).isEmpty)
    }
}
