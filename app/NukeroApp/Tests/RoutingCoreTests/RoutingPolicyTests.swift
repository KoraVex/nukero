import CoreRuntime
import Foundation
import NukeroSchema
@testable import RoutingCore
import XCTest

/// Stage 5: routing policy is proven on the compiled sing-box config, not assumed.
final class RoutingPolicyTests: XCTestCase {
    private var tmp: URL!
    private var paths: NukeroPaths!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("routing-policy-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        paths = NukeroPaths.under(root: tmp.path)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: tmp) }

    private func rules(apps: [JSONValue] = [], domains: [JSONValue] = [], presets: [String: Bool]) -> JSONValue {
        .object([
            "apps": .array(apps),
            "domains": .array(domains),
            "ipRules": .array([]),
            "presets": .object(presets.mapValues { JSONValue.bool($0) }),
        ])
    }

    private func domain(_ d: String, _ action: String) -> JSONValue {
        .object(["id": .string(d), "domain": .string(d), "action": .string(action), "enabled": .bool(true)])
    }

    private func app(_ path: String, _ action: String) -> JSONValue {
        .object(["bundlePath": .string(path), "action": .string(action), "enabled": .bool(true)])
    }

    private func routeRules(_ cfg: JSONValue) -> [[String: JSONValue]] {
        (cfg["route"]?["rules"]?.arrayValue ?? []).compactMap(\.objectValue)
    }

    private func index(of domain: String, in rules: [[String: JSONValue]]) -> Int? {
        rules.firstIndex { ($0["domain_suffix"]?.arrayValue?.compactMap(\.stringValue) ?? []).contains(domain) }
    }

    private func appIndex(_ needle: String, in rules: [[String: JSONValue]]) -> Int? {
        rules.firstIndex { rule in
            let all = (rule["process_path"]?.arrayValue ?? []) + (rule["process_path_regex"]?.arrayValue ?? [])
            return all.contains { $0.stringValue?.contains(needle) == true }
        }
    }

    // MARK: "Всё через VPN" = the built-in profile's presets (aiServicesProxy true, ruDirect false)

    private let allVPN = ["aiServicesProxy": true, "ruDirect": false, "blockQuic": true, "udpProxy": true, "blockAds": false]

    func testAllVPNHasNoPublicDirectRouteAndNoDirectDNS() throws {
        let cfg = try SingBoxBuilder.buildConfig(rules: rules(presets: allVPN), relayIPs: ["203.0.113.10"], apiSecret: "s", paths: paths)
        let direct = routeRules(cfg).filter { $0["outbound"]?.stringValue == "direct" }
        XCTAssertEqual(direct.count, 1, "only the private-IP exception may be direct")
        XCTAssertEqual(direct.first?["ip_is_private"]?.boolValue, true)
        XCTAssertEqual(cfg["route"]?["final"]?.stringValue, "xray-upstream")
        let dnsRules = (cfg["dns"]?["rules"]?.arrayValue ?? []).compactMap(\.objectValue)
        XCTAssertFalse(dnsRules.contains { $0["server"]?.stringValue == "dns-direct" }, "no rule may resolve via dns-direct")
        XCTAssertFalse(routeRules(cfg).contains { $0["rule_set"] != nil }, "no RU rule-set routing in this profile")
    }

    func testAIDomainsGoToTheTunnelUnderAllVPN() throws {
        let cfg = try SingBoxBuilder.buildConfig(rules: rules(presets: allVPN), apiSecret: "s", paths: paths)
        let rr = routeRules(cfg)
        XCTAssertFalse(RoutingDefaults.aiProxyDomains.isEmpty)
        for d in RoutingDefaults.aiProxyDomains {
            let i = try XCTUnwrap(index(of: d, in: rr), "\(d) has no explicit rule")
            XCTAssertEqual(rr[i]["outbound"]?.stringValue, "xray-upstream", d)
        }
    }

    // MARK: block beats app exceptions (owner decision)

    func testBlockedDomainBeatsDirectApp() throws {
        let r = rules(
            apps: [app("/Applications/Browser.app", "direct")],
            domains: [domain("ads.example.com", "block"), domain("video.example.net", "proxy")],
            presets: allVPN)
        let rr = routeRules(try SingBoxBuilder.buildConfig(rules: r, apiSecret: "s", paths: paths))
        let block = try XCTUnwrap(index(of: "ads.example.com", in: rr))
        let appI = try XCTUnwrap(appIndex("Browser", in: rr))
        let proxy = try XCTUnwrap(index(of: "video.example.net", in: rr))
        XCTAssertEqual(rr[block]["action"]?.stringValue, "reject")
        XCTAssertLessThan(block, appI, "a blocked domain must be rejected before any app rule can send it out")
        XCTAssertGreaterThan(proxy, appI, "non-block domain rules keep their place below the app rules")
    }

    func testRaisingBlocksKeepsNarrowerExceptionsAheadOfBroaderBlocks() throws {
        let r = rules(
            apps: [app("/Applications/Browser.app", "direct")],
            domains: [domain("example.com", "block"), domain("www.example.com", "proxy"), domain("a.b.example.com", "direct")],
            presets: allVPN)
        let rr = routeRules(try SingBoxBuilder.buildConfig(rules: r, apiSecret: "s", paths: paths))
        let appI = try XCTUnwrap(appIndex("Browser", in: rr))
        let broad = try XCTUnwrap(index(of: "example.com", in: rr))
        let www = try XCTUnwrap(index(of: "www.example.com", in: rr))
        let deep = try XCTUnwrap(index(of: "a.b.example.com", in: rr))
        XCTAssertLessThan(deep, www)
        XCTAssertLessThan(www, broad, "a narrower exception must never be shadowed by the broader block")
        XCTAssertLessThan(broad, appI, "the block is still above the app rules")
    }

    func testDNSRulesKeepSpecificityOrder() throws {
        let r = rules(domains: [domain("example.com", "block"), domain("www.example.com", "proxy")], presets: allVPN)
        let cfg = try SingBoxBuilder.buildConfig(rules: r, apiSecret: "s", paths: paths)
        let dns = (cfg["dns"]?["rules"]?.arrayValue ?? []).compactMap(\.objectValue)
        let www = try XCTUnwrap(index(of: "www.example.com", in: dns))
        let broad = try XCTUnwrap(index(of: "example.com", in: dns))
        XCTAssertLessThan(www, broad)
    }

    func testQUICRejectAndUDPRejectOrdering() throws {
        var p = allVPN; p["udpProxy"] = false
        let rr = routeRules(try SingBoxBuilder.buildConfig(rules: rules(domains: [domain("example.com", "direct")], presets: p),
                                                           apiSecret: "s", paths: paths))
        let quic = try XCTUnwrap(rr.firstIndex { $0["port"]?.intValue == 443 && $0["network"]?.stringValue == "udp" })
        let priv = try XCTUnwrap(rr.firstIndex { $0["ip_is_private"]?.boolValue == true })
        let dom = try XCTUnwrap(index(of: "example.com", in: rr))
        let udpReject = try XCTUnwrap(rr.lastIndex { $0["network"]?.stringValue == "udp" && $0["port"] == nil })
        XCTAssertLessThan(quic, priv)
        XCTAssertLessThan(priv, dom)
        XCTAssertLessThan(dom, udpReject, "the final UDP reject sits below every explicit rule")
    }

    // MARK: real sing-box

    func testBlockOverAppConfigPassesRealSingBoxCheck() throws {
        let candidates = (ProcessInfo.processInfo.environment["NUKERO_SINGBOX_BIN"].map { [$0] } ?? []) + ["/usr/local/libexec/nukero-singbox", "/opt/homebrew/bin/sing-box", "/usr/local/bin/sing-box"]
        guard let bin = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw XCTSkip("sing-box binary not found")
        }
        let r = rules(
            apps: [app("/Applications/Browser.app", "direct"), app("/usr/bin/curl", "proxy")],
            domains: [domain("example.com", "block"), domain("www.example.com", "proxy"), domain("cdn.example.net", "direct")],
            presets: allVPN)
        let cfg = try SingBoxBuilder.buildConfig(rules: r, relayIPs: ["203.0.113.10"], apiSecret: "s", paths: paths)
        let path = tmp.appendingPathComponent("sb.json").path
        try cfg.encodeData(pretty: true, sortedKeys: false).write(to: URL(fileURLWithPath: path))
        let res = BoundedProcess().run(bin, ["check", "-c", path], timeout: 20)
        XCTAssertTrue(res.succeeded, "sing-box check failed: \(res.stderr)")
    }
}
