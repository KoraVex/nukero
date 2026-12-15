import Foundation
@testable import VPNGuardApp
import VPNGuardSchema
import XCTest

final class Phase5PowerUserTests: XCTestCase {
    func testRuleProfilesStoreCRUDAndJSONRoundTrip() throws {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vpnguard-profiles-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let store = RuleProfilesStore(directoryURL: dir)
        XCTAssertEqual(store.loadAll().count, 2) // 2 built-ins

        let custom = RuleProfile(
            name: "Work Profile",
            rules: UserRules(
                apps: [],
                domains: [DomainRule(domain: "corp.example.com", action: .proxy)],
                ipRules: [IPRule(cidr: "203.0.113.0/24", action: .direct)],
                presets: PresetsConfig(aiServicesProxy: true, ruDirect: false, blockQuic: true, udpProxy: true, blockAds: true),
                dns: DNSConfig(remote: DNSUpstreamConfig(preset: "adguard"), direct: .defaultDirect)
            )
        )
        try store.saveCustom(custom)
        XCTAssertEqual(store.loadCustom().count, 1)
        XCTAssertEqual(store.loadAll().count, 3)

        let exported = try store.exportProfileJSON(custom)
        let imported = try store.importProfileJSON(exported)
        XCTAssertEqual(imported.name, "Work Profile")
        XCTAssertEqual(imported.rules.ipRules.count, 1)
        XCTAssertEqual(imported.rules.dns.remote.preset, "adguard")
        XCTAssertEqual(store.loadCustom().count, 2)

        try store.deleteCustom(id: custom.id)
        XCTAssertEqual(store.loadCustom().count, 1)
    }
}
