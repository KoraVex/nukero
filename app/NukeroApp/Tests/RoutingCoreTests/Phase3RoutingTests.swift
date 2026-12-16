import CoreRuntime
import Foundation
import RoutingCore
import NukeroSchema
import XCTest

final class Phase3RoutingTests: XCTestCase {
    private var tmpDir: URL!
    private var paths: NukeroPaths!

    override func setUpWithError() throws {
        tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nukero-phase3-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        paths = NukeroPaths.under(root: tmpDir.path)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpDir)
    }

    func testIPRulesNormalizationSpecificityGroupingAndGuards() throws {
        // Normalization: single IP -> /32, host bits masked
        let n1 = try IPRules.normalizeIPv4CIDR("203.0.113.42")
        XCTAssertEqual(n1.cidr, "203.0.113.42/32")
        let n2 = try IPRules.normalizeIPv4CIDR("203.0.113.42/24")
        XCTAssertEqual(n2.cidr, "203.0.113.0/24")

        // Reject IPv6
        XCTAssertThrowsError(try IPRules.normalizeIPv4CIDR("2001:db8::/32"))

        // Reject broad direct (< /8) to protect fail-closed invariant
        XCTAssertThrowsError(try IPRules.compile(rawRules: [
            ["cidr": .string("0.0.0.0/0"), "action": .string("direct"), "enabled": .bool(true)],
        ]))
        XCTAssertThrowsError(try IPRules.compile(rawRules: [
            ["cidr": .string("0.0.0.0/1"), "action": .string("direct"), "enabled": .bool(true)],
        ]))
        XCTAssertThrowsError(try IPRules.compile(rawRules: [
            ["cidr": .string("128.0.0.0/7"), "action": .string("direct"), "enabled": .bool(true)],
        ]))

        // Specificity sorting & adjacent grouping
        let compiled = try IPRules.compile(
            rawRules: [
                ["cidr": .string("203.0.113.0/24"), "action": .string("direct"), "enabled": .bool(true)],
                ["cidr": .string("203.0.113.55"), "action": .string("proxy"), "enabled": .bool(true)],
                ["cidr": .string("198.51.100.10"), "action": .string("proxy"), "enabled": .bool(true)],
                ["cidr": .string("192.168.1.5"), "action": .string("block"), "enabled": .bool(true)],
            ],
            relayIPs: ["198.51.100.10"]
        )
        // /32 rules come before /24
        XCTAssertEqual(compiled.first?.prefixLength, 32)
        XCTAssertEqual(compiled.last?.cidr, "203.0.113.0/24")
        // Excluded range warnings for RFC1918 & relay IP
        XCTAssertNotNil(compiled.first(where: { $0.cidr == "192.168.1.5/32" })?.warning)
        XCTAssertNotNil(compiled.first(where: { $0.cidr == "198.51.100.10/32" })?.warning)
        XCTAssertNil(compiled.first(where: { $0.cidr == "203.0.113.55/32" })?.warning)

        let grouped = IPRules.groupAdjacent(compiled)
        XCTAssertGreaterThanOrEqual(grouped.count, 2)
    }

    func testConfigurableDoHPresetsAndCustomValidation() throws {
        let rules: JSONValue = .object([
            "apps": .array([]),
            "domains": .array([]),
            "ipRules": .array([
                .object(["cidr": .string("203.0.113.0/24"), "action": .string("direct"), "enabled": .bool(true)]),
            ]),
            "presets": .object(["aiServicesProxy": .bool(false), "ruDirect": .bool(false), "blockQuic": .bool(true), "udpProxy": .bool(true)]),
            "dns": .object([
                "remote": .object(["preset": .string("adguard")]),
                "direct": .object([
                    "preset": .string("custom"),
                    "server": .string("9.9.9.9"),
                    "port": .int(443),
                    "path": .string("/dns-query"),
                    "serverName": .string("dns.quad9.net"),
                ]),
            ]),
        ])

        let cfg = try SingBoxBuilder.buildConfig(rules: rules, relayIPs: ["203.0.113.1"], apiSecret: "sec", paths: paths)
        let servers = try XCTUnwrap(cfg["dns"]?["servers"]?.arrayValue)
        XCTAssertEqual(servers.count, 2)
        // Remote = AdGuard DoH via xray-upstream
        XCTAssertEqual(servers[0]["type"]?.stringValue, "https")
        XCTAssertEqual(servers[0]["server"]?.stringValue, "94.140.14.14")
        XCTAssertEqual(servers[0]["detour"]?.stringValue, "xray-upstream")
        XCTAssertEqual(servers[0]["tls"]?["server_name"]?.stringValue, "dns.adguard-dns.com")
        // Direct = Custom IPv4 + SNI
        XCTAssertEqual(servers[1]["type"]?.stringValue, "https")
        XCTAssertEqual(servers[1]["server"]?.stringValue, "9.9.9.9")
        XCTAssertEqual(servers[1]["tls"]?["server_name"]?.stringValue, "dns.quad9.net")

        // Reject domain hostname in custom DoH server (must be IPv4 literal)
        XCTAssertThrowsError(try SingBoxBuilder.buildDoHServer(
            tag: "dns-remote",
            config: ["preset": .string("custom"), "server": .string("dns.google")],
            defaultPreset: "cloudflare",
            detour: "xray-upstream"
        ))

        // Explain warns when domain uses dns-remote while ipRules exist
        let explained = DomainRules.explain(target: "example.com", rules: rules)
        let warnings = explained["warnings"]?.arrayValue ?? []
        XCTAssertFalse(warnings.isEmpty)
    }

    func testBundledRulesetsAreStrictlyLocalAndBelowUserRules() throws {
        try FileManager.default.createDirectory(atPath: paths.rulesetsDir, withIntermediateDirectories: true)
        let gsRu = (paths.rulesetsDir as NSString).appendingPathComponent(RulesetStore.geositeRuFile)
        let giRu = (paths.rulesetsDir as NSString).appendingPathComponent(RulesetStore.geoipRuFile)
        let gsAds = (paths.rulesetsDir as NSString).appendingPathComponent(RulesetStore.geositeAdsFile)
        try Data([0x53, 0x52, 0x53, 0x01]).write(to: URL(fileURLWithPath: gsRu))
        try Data([0x53, 0x52, 0x53, 0x01]).write(to: URL(fileURLWithPath: giRu))
        try Data([0x53, 0x52, 0x53, 0x01]).write(to: URL(fileURLWithPath: gsAds))

        let rules: JSONValue = .object([
            "apps": .array([]),
            "domains": .array([
                .object(["domain": .string("custom.ru"), "action": .string("proxy"), "enabled": .bool(true)]),
            ]),
            "presets": .object([
                "aiServicesProxy": .bool(false),
                "ruDirect": .bool(true),
                "blockQuic": .bool(true),
                "udpProxy": .bool(true),
                "blockAds": .bool(true),
            ]),
        ])

        let cfg = try SingBoxBuilder.buildConfig(rules: rules, relayIPs: ["203.0.113.1"], apiSecret: "sec", paths: paths)
        let ruleSets = try XCTUnwrap(cfg["route"]?["rule_set"]?.arrayValue)
        XCTAssertEqual(ruleSets.count, 3)

        // Contract: every rule_set MUST be local binary strictly inside paths.rulesetsDir (NEVER remote)
        for rs in ruleSets {
            XCTAssertEqual(rs["type"]?.stringValue, "local")
            XCTAssertEqual(rs["format"]?.stringValue, "binary")
            let p = rs["path"]?.stringValue ?? ""
            XCTAssertTrue(p.hasPrefix(paths.rulesetsDir + "/"), "rule_set path escaped rulesetsDir: \(p)")
        }

        // User domain rule must appear BEFORE rule_set rules in BOTH dns.rules and route.rules
        let dnsRules = try XCTUnwrap(cfg["dns"]?["rules"]?.arrayValue)
        let userDNSIdx = dnsRules.firstIndex(where: { ($0["domain_suffix"]?.arrayValue ?? []).contains(.string("custom.ru")) })
        let rsDNSIdx = dnsRules.firstIndex(where: { $0["rule_set"] != nil })
        XCTAssertNotNil(userDNSIdx)
        XCTAssertNotNil(rsDNSIdx)
        XCTAssertLessThan(userDNSIdx!, rsDNSIdx!)

        let routeRules = try XCTUnwrap(cfg["route"]?["rules"]?.arrayValue)
        let userRouteIdx = routeRules.firstIndex(where: { ($0["domain_suffix"]?.arrayValue ?? []).contains(.string("custom.ru")) })
        let rsRouteIdx = routeRules.firstIndex(where: { $0["rule_set"] != nil })
        XCTAssertNotNil(userRouteIdx)
        XCTAssertNotNil(rsRouteIdx)
        XCTAssertLessThan(userRouteIdx!, rsRouteIdx!)
    }

    func testRulesetsRejectSymlinksAndWritableFiles() throws {
        try FileManager.default.createDirectory(atPath: paths.rulesetsDir, withIntermediateDirectories: true)
        let target = tmpDir.appendingPathComponent("elsewhere.srs").path
        try Data([0x53, 0x52, 0x53, 0x01]).write(to: URL(fileURLWithPath: target))
        let link = (paths.rulesetsDir as NSString).appendingPathComponent(RulesetStore.geositeRuFile)
        try FileManager.default.createSymbolicLink(atPath: link, withDestinationPath: target)
        XCTAssertNil(RulesetStore.localRulesetPath(fileName: RulesetStore.geositeRuFile, paths: paths))

        let gi = (paths.rulesetsDir as NSString).appendingPathComponent(RulesetStore.geoipRuFile)
        try Data([0x53, 0x52, 0x53, 0x01]).write(to: URL(fileURLWithPath: gi))
        try FileManager.default.setAttributes([.posixPermissions: 0o666], ofItemAtPath: gi)
        XCTAssertNil(RulesetStore.localRulesetPath(fileName: RulesetStore.geoipRuFile, paths: paths))
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: gi)
        XCTAssertEqual(RulesetStore.localRulesetPath(fileName: RulesetStore.geoipRuFile, paths: paths), gi)
    }

    /// The pinned `.srs` files from `scripts/fetch-third-party.sh` must pass the real `sing-box check`
    /// with the exact config `SingBoxBuilder` emits (rule_set referenced from dns.rules and route.rules).
    func testPinnedRulesetsPassRealSingBoxCheck() throws {
        let singbox = ProcessInfo.processInfo.environment["NUKERO_SINGBOX_BIN"] ?? "/usr/local/libexec/nukero-singbox"
        guard FileManager.default.isExecutableFile(atPath: singbox) else {
            throw XCTSkip("nukero-singbox not installed")
        }
        let cacheRoot = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Caches/Nukero/third_party")
        let candidates = (try? FileManager.default.contentsOfDirectory(atPath: cacheRoot)) ?? []
        guard let srcDir = candidates
            .map({ (cacheRoot as NSString).appendingPathComponent("\($0)/rulesets") })
            .first(where: { FileManager.default.fileExists(atPath: ($0 as NSString).appendingPathComponent(RulesetStore.geositeRuFile)) })
        else {
            throw XCTSkip("pinned rule-sets not cached (run scripts/fetch-third-party.sh)")
        }
        try FileManager.default.createDirectory(atPath: paths.rulesetsDir, withIntermediateDirectories: true)
        for name in [RulesetStore.geositeRuFile, RulesetStore.geoipRuFile, RulesetStore.geositeAdsFile] {
            try FileManager.default.copyItem(
                atPath: (srcDir as NSString).appendingPathComponent(name),
                toPath: (paths.rulesetsDir as NSString).appendingPathComponent(name)
            )
        }
        let rules: JSONValue = .object([
            "apps": .array([]),
            "domains": .array([]),
            "presets": .object(["ruDirect": .bool(true), "blockAds": .bool(true)]),
        ])
        let cfg = try SingBoxBuilder.buildConfig(rules: rules, relayIPs: ["203.0.113.1"], apiSecret: "sec", paths: paths)
        XCTAssertEqual(cfg["route"]?["rule_set"]?.arrayValue?.count, 3)
        let cfgPath = tmpDir.appendingPathComponent("sing-box.json").path
        try cfg.encodeData(pretty: true, sortedKeys: false).write(to: URL(fileURLWithPath: cfgPath))
        let res = BoundedProcess().run(singbox, ["check", "-c", cfgPath], timeout: 20)
        XCTAssertTrue(res.succeeded, "sing-box check failed: \(res.stderr)")
    }
}
