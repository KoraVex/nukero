import Foundation
@testable import VPNGuardApp
import VPNGuardSchema
import XCTest

final class HappRoutingImporterTests: XCTestCase {
    private var base: UserRules {
        var rules = UserRules.empty
        rules.apps = [AppRule(name: "Safari", bundlePath: "/Applications/Safari.app", action: .proxy)]
        rules.domains = [DomainRule(domain: "old.example.com", action: .direct)]
        rules.presets.blockQuic = false
        rules.presets.udpProxy = false
        rules.presets.blockAds = true
        return rules
    }

    /// Happ's documented custom profile shape (example values).
    private let profileJSON = #"""
    {
        "Name": "Россия напрямую",
        "GlobalProxy": "true",
        "RemoteDNSType": "DoH",
        "RemoteDNSDomain": "https://cloudflare-dns.com/dns-query",
        "RemoteDNSIP": "1.1.1.1",
        "DomesticDNSType": "DoH",
        "DomesticDNSDomain": "https://dns.example.net/resolve",
        "DomesticDNSIP": "203.0.113.53",
        "Geoipurl": "https://example.com/geoip.dat",
        "Geositeurl": "https://example.com/geosite.dat",
        "DnsHosts": {"cloudflare-dns.com": "1.1.1.1"},
        "DirectSites": ["geosite:category-ru", "domain:example.ru", "full:www.example.org", "regexp:.*\\.cn$", "*.shop.example.com"],
        "DirectIp": ["geoip:ru", "geoip:private", "10.0.0.0/8", "192.168.0.0/16", "224.0.0.0/4", "255.255.255.255", "198.51.100.7", "100.0.0.0/6"],
        "ProxySites": ["geosite:google", "domain:chat.example.com", "keyword:video"],
        "ProxyIp": ["203.0.113.0/24", "2001:db8::/32"],
        "BlockSites": ["geosite:category-ads-all", "domain:ads.example.com", "domain:example.ru"],
        "BlockIp": ["geoip:ads"],
        "DomainStrategy": "IPIfNonMatch",
        "FakeDNS": "true"
    }
    """#

    func testConvertsDocumentedProfile() throws {
        let base = self.base
        let r = try HappRoutingImporter.convert(profileJSON, base: base)
        XCTAssertEqual(r.name, "Россия напрямую")
        XCTAssertFalse(r.activate)

        let domains = Dictionary(uniqueKeysWithValues: r.rules.domains.map { ($0.domain, $0.action) })
        // block beats direct for the same host; old user domains are replaced by the profile.
        XCTAssertEqual(domains, [
            "example.ru": .block,
            "www.example.org": .direct,
            "shop.example.com": .direct,
            "chat.example.com": .proxy,
            "ads.example.com": .block,
        ])
        XCTAssertEqual(r.widenedEntries, ["full:www.example.org"])

        let ips = Dictionary(uniqueKeysWithValues: r.rules.ipRules.map { ($0.cidr, $0.action) })
        XCTAssertEqual(ips, ["198.51.100.7/32": .direct, "203.0.113.0/24": .proxy])
        XCTAssertEqual(Set(r.alreadyBypassed), ["geoip:private", "10.0.0.0/8", "192.168.0.0/16", "224.0.0.0/4", "255.255.255.255"])
        XCTAssertEqual(Set(r.skippedEntries), ["regexp:.*\\.cn$", "geosite:google", "keyword:video", "2001:db8::/32", "geoip:ads", "100.0.0.0/6"])

        XCTAssertTrue(r.rules.presets.ruDirect)
        XCTAssertTrue(r.rules.presets.blockAds)
        // Machine settings are kept from the current rules.
        XCTAssertEqual(r.rules.apps, base.apps)
        XCTAssertFalse(r.rules.presets.blockQuic)
        XCTAssertFalse(r.rules.presets.udpProxy)

        XCTAssertEqual(r.rules.dns.remote, DNSUpstreamConfig(preset: "cloudflare"))
        XCTAssertEqual(r.rules.dns.direct, DNSUpstreamConfig(
            preset: "custom", server: "203.0.113.53", port: 443, path: "/resolve", serverName: "dns.example.net"
        ))
        XCTAssertTrue(r.issues.contains(.dnsHostsIgnored(1)))
        XCTAssertTrue(r.issues.contains(.fakeDNSIgnored))
        XCTAssertFalse(r.issues.contains(.globalProxyOff))
    }

    func testRoutingLinkAndOnAddFlag() throws {
        let link = "happ://routing/onadd/" + Data(profileJSON.utf8).base64EncodedString()
        let r = try HappRoutingImporter.convert(link, base: base)
        XCTAssertTrue(r.activate)
        XCTAssertEqual(r.name, "Россия напрямую")
    }

    func testGlobalProxyOffIsReportedNeverApplied() throws {
        let json = #"{"Name":"Only list","GlobalProxy":false,"ProxySites":["domain:example.com"]}"#
        let r = try HappRoutingImporter.convert(json, base: .empty)
        XCTAssertTrue(r.issues.contains(.globalProxyOff))
        XCTAssertEqual(r.rules.domains.map(\.domain), ["example.com"])
        XCTAssertFalse(r.rules.presets.ruDirect)
    }

    func testNonDoHDnsIsNotMappedAndKeepsCurrent() throws {
        let json = #"{"DirectSites":["domain:example.ru"],"RemoteDNSType":"DoU","RemoteDNSIP":"8.8.8.8","DomesticDNSType":"DoH","DomesticDNSDomain":"https://dns.example.net/dns-query","DomesticDNSIP":"dns.example.net"}"#
        var current = UserRules.empty
        current.dns.remote = DNSUpstreamConfig(preset: "quad9")
        let r = try HappRoutingImporter.convert(json, base: current)
        XCTAssertEqual(r.rules.dns.remote, DNSUpstreamConfig(preset: "quad9"))
        XCTAssertEqual(r.rules.dns.direct, current.dns.direct)
        XCTAssertEqual(r.issues.filter {
            if case .remoteDNSNotMapped = $0 { return true }
            if case .directDNSNotMapped = $0 { return true }
            return false
        }.count, 2)
    }

    func testRejectsNonProfilesAndEmptyProfiles() {
        XCTAssertThrowsError(try HappRoutingImporter.convert(#"{"name":"x","rules":{}}"#, base: .empty)) {
            XCTAssertEqual($0 as? HappRoutingImporter.ImportError, .notAProfile)
        }
        XCTAssertThrowsError(try HappRoutingImporter.convert("happ://crypt5/QUJD", base: .empty)) {
            XCTAssertEqual($0 as? HappRoutingImporter.ImportError, .notAProfile)
        }
        XCTAssertThrowsError(try HappRoutingImporter.convert(#"{"DirectSites":["regexp:.*"],"GlobalProxy":"true"}"#, base: .empty)) {
            XCTAssertEqual($0 as? HappRoutingImporter.ImportError, .empty)
        }
    }

    func testNameIsCleanedAndBounded() throws {
        let long = String(repeating: "N", count: 100)
        let json = "{\"Name\":\"\\u202E\(long)\",\"DirectSites\":[\"domain:example.ru\"]}"
        let r = try HappRoutingImporter.convert(json, base: .empty)
        XCTAssertEqual(r.name, String(repeating: "N", count: 64))
        let unnamed = try HappRoutingImporter.convert(#"{"DirectSites":["domain:example.ru"]}"#, base: .empty)
        XCTAssertFalse(unnamed.name.isEmpty)
    }

    func testLongListsAreTruncated() throws {
        let many = (0..<(HappRoutingImporter.maxEntriesPerList + 5)).map { "\"domain:h\($0).example.com\"" }.joined(separator: ",")
        let r = try HappRoutingImporter.convert("{\"DirectSites\":[\(many)]}", base: .empty)
        XCTAssertEqual(r.domainRules, HappRoutingImporter.maxEntriesPerList)
        XCTAssertTrue(r.issues.contains(.listTruncated("directsites")))
    }

    func testDeepLinkUnwrapsHappAdd() throws {
        let inner = "https://panel.example.com/sub/abc"
        let url = try XCTUnwrap(URL(string: "vpnguard://import/happ://add/\(inner)"))
        XCTAssertEqual(DeepLinkParser.parse(url), .subscription(url: inner, displayHost: "panel.example.com"))
    }
}
