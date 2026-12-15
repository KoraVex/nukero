import BypassProbeCore
import CoreRuntime
import Foundation
import ServerCore
import StateCore
import SysNetCore
import VPNGuardSchema
import XCTest

private struct MockPhase4Prober: BypassProbing {
    func resolveHostIPv4(_ host: String) -> [String] { ["203.0.113.77"] }
    func physicalDefaultInterface() -> String? { "en0" }
}

final class Phase4AntiDPIHysteriaTests: XCTestCase {
    func testFinalmaskFragmentAndUDPNoiseWithoutFreedom() throws {
        let uri = "vless://11111111-1111-4111-8111-111111111111@203.0.113.77:443?security=tls&sni=example.com&fragment=tlshello,100-200,10-20#FragNode"
        let profile = try VlessURIParser.parse(uri, prober: MockPhase4Prober())
        let cfg = try XCTUnwrap(profile["xrayConfig"]?.objectValue)

        // Contract: ZERO freedom/direct outbounds
        let outbounds = try XCTUnwrap(cfg["outbounds"]?.arrayValue)
        for item in outbounds {
            let proto = (item["protocol"]?.stringValue ?? "").lowercased()
            XCTAssertNotEqual(proto, "freedom")
            XCTAssertNotEqual(proto, "direct")
        }

        let tcpMasks = outbounds[0]["streamSettings"]?["finalmask"]?["tcp"]?.arrayValue ?? []
        XCTAssertEqual(tcpMasks.count, 1)
        XCTAssertEqual(tcpMasks[0]["type"]?.stringValue, "fragment")
        XCTAssertEqual(tcpMasks[0]["settings"]?["packets"]?.stringValue, "tlshello")
        XCTAssertEqual(tcpMasks[0]["settings"]?["length"]?.stringValue, "100-200")
        XCTAssertEqual(tcpMasks[0]["settings"]?["interval"]?.stringValue, "10-20")

        // Invalid fragment rejected
        XCTAssertThrowsError(try XrayConfigBuilder.parseFragmentQueryParam("bad,100-200,10-20"))
        XCTAssertThrowsError(try XrayConfigBuilder.parseFragmentQueryParam("tlshello,99999,10"))

        // UDP noise mask
        let noise = try XrayConfigBuilder.buildUDPNoiseMask(randRange: "10-20", delayRange: "10-16", reset: 0)
        XCTAssertEqual(noise["type"]?.stringValue, "noise")
        XCTAssertThrowsError(try XrayConfigBuilder.buildUDPNoiseMask(randRange: "99999"))

        // Live Xray run -test validation when binary is present
        if FileManager.default.isExecutableFile(atPath: "/usr/local/libexec/vpnguard-xray") {
            let res = XrayConfigBuilder.validateConfig(cfg)
            XCTAssertTrue(res.ok, "Xray rejected finalmask fragment config: \(res.message)")
        }
    }

    func testHysteria2ParsingPortHoppingPFEgressAndRedaction() throws {
        let uri = "hysteria2://my-secret-auth@203.0.113.77:443?sni=hy2.example.com&obfs=salamander&obfs-password=salamander-pass&mport=20000-20500#Hy2Node"
        let parsed = try ServerImport.parseServerText(uri, prober: MockPhase4Prober())
        XCTAssertEqual(parsed.detectedFormat, ServerImport.formatHysteria2)
        XCTAssertEqual(parsed.profile["protocol"]?.stringValue, "hysteria")
        XCTAssertEqual(parsed.profile["portRange"]?.stringValue, "20000-20500")

        let cfg = try XCTUnwrap(parsed.profile["xrayConfig"]?.objectValue)
        let ep = RelayEndpointResolver.extractXrayEndpoint(cfg)
        XCTAssertEqual(ep.address, "203.0.113.77")
        XCTAssertEqual(ep.port, 443)

        let range = try XCTUnwrap(RelayEndpointResolver.extractPortRange(from: parsed.profile))
        XCTAssertEqual(range.start, 20000)
        XCTAssertEqual(range.end, 20500)

        // PF egress rule with UDP port range + pfctl -n syntax check
        let pfRule = try PFEgress.rule(ips: ["203.0.113.77"], port: "443", udpPortRange: range)
        XCTAssertTrue(pfRule.contains("proto udp from any to { 203.0.113.77 } port 20000:20500 group 889"))
        XCTAssertFalse(pfRule.contains("proto { tcp, udp }"))

        let tmpPF = FileManager.default.temporaryDirectory.appendingPathComponent("hy2-egress-\(UUID().uuidString).pf")
        defer { try? FileManager.default.removeItem(at: tmpPF) }
        try Data(pfRule.utf8).write(to: tmpPF)
        let pfCheck = BoundedProcess().run("/sbin/pfctl", ["-n", "-f", tmpPF.path], timeout: 5)
        XCTAssertTrue(pfCheck.succeeded, "pfctl -n rejected Hy2 port-range rule: \(pfCheck.stderr)")

        // Reject port range wider than 10,000 ports
        XCTAssertThrowsError(try PFEgress.validatePortRange("10000-30000"))
        XCTAssertThrowsError(try Hysteria2URIParser.parse("hy2://auth@203.0.113.77:443?mport=1000-50000", prober: MockPhase4Prober()))

        // Reject Hysteria 2 as 2-hop exit behind TCP relay
        let vlessRelay = try VlessURIParser.parse(
            "vless://11111111-1111-4111-8111-111111111111@203.0.113.10:443?security=tls&sni=entry.example.com#Entry",
            prober: MockPhase4Prober()
        )
        let relayCfg = try XCTUnwrap(vlessRelay["xrayConfig"]?.objectValue)
        XCTAssertThrowsError(try XrayConfigBuilder.buildChainedConfig(exitConfig: cfg, relayConfig: relayCfg))

        // SecretRedactor redacts hy2://, hysteria2://, and obfs-password=
        XCTAssertFalse(SecretRedactor.redact(uri).contains("my-secret-auth"))
        XCTAssertFalse(SecretRedactor.redact("hy2://secret@203.0.113.77:443").contains("secret"))
        XCTAssertFalse(SecretRedactor.redact("?obfs-password=topsecret&sni=a").contains("topsecret"))

        // Live Xray run -test validation when binary is present
        if FileManager.default.isExecutableFile(atPath: "/usr/local/libexec/vpnguard-xray") {
            let res = XrayConfigBuilder.validateConfig(cfg)
            XCTAssertTrue(res.ok, "Xray rejected Hysteria 2 config: \(res.message)")
        }
    }
}
