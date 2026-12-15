import Foundation
import NukeroSchema
@testable import NukeroApp
import XCTest

final class RoutingPolicyUITests: XCTestCase {
    private func rules(ruDirect: Bool = false) -> UserRules {
        UserRules(
            apps: [
                AppRule(id: "1", name: "A", bundlePath: "/Applications/A.app", action: .direct, enabled: true),
                AppRule(id: "2", name: "B", bundlePath: "/Applications/B.app", action: .direct, enabled: false),
                AppRule(id: "3", name: "C", bundlePath: "/Applications/C.app", action: .proxy, enabled: true),
            ],
            domains: [
                DomainRule(id: "1", domain: "bank.example.com", action: .direct, enabled: true),
                DomainRule(id: "2", domain: "ads.example.com", action: .block, enabled: true),
            ],
            ipRules: [IPRule(id: "1", cidr: "203.0.113.0/24", action: .direct, enabled: true)],
            presets: PresetsConfig(aiServicesProxy: true, ruDirect: ruDirect, blockQuic: true, udpProxy: true, blockAds: false),
            dns: .default
        )
    }

    func testBuiltInAllVPNExplicitlyKeepsAIServicesThroughTheTunnel() throws {
        let allVPN = try XCTUnwrap(RuleProfilesStore.builtInProfiles.first { $0.id == "builtin-all-vpn" })
        XCTAssertTrue(allVPN.rules.presets.aiServicesProxy, "the toggle must not read 'off' in the all-VPN profile")
        XCTAssertFalse(allVPN.rules.presets.ruDirect)
        let current = rules()
        let next = allVPN.applied(to: current)
        XCTAssertTrue(next.presets.aiServicesProxy, "applying the profile keeps the flag")
        XCTAssertTrue(allVPN.matches(next))
    }

    func testDirectExceptionsCountOnlyEnabledDirectRules() {
        let s = DirectExceptions.summary(for: rules())
        XCTAssertEqual(s.customCount, 3, "one app, one domain, one CIDR")
        XCTAssertFalse(s.ruPreset)
        XCTAssertEqual(DirectExceptions.summary(for: rules(ruDirect: true)).ruPreset, true)
        XCTAssertEqual(DirectExceptions.summary(for: UserRules.empty).customCount, 0)
    }

    func testAllVPNProfileShowsNoDirectExceptions() throws {
        let allVPN = try XCTUnwrap(RuleProfilesStore.builtInProfiles.first { $0.id == "builtin-all-vpn" })
        let s = DirectExceptions.summary(for: allVPN.rules)
        XCTAssertEqual(s.customCount, 0)
        XCTAssertFalse(s.ruPreset)
        XCTAssertEqual(s.text, L("Нет"))
    }

    @MainActor func testCaptivePauseWarningNamesTheConsequence() {
        let text = CaptivePauseConsent.message(seconds: 300)
        XCTAssertTrue(text.contains("5"))
        XCTAssertFalse(CaptivePauseConsent.title.isEmpty)
    }
}
