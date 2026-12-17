import BypassProbeCore
import Foundation
import NukeroSchema
import ServerCore
import XCTest

private struct ManualLinkProber: BypassProbing {
    func resolveHostIPv4(_ host: String) -> [String] { ["203.0.113.10"] }
    func physicalDefaultInterface() -> String? { "en0" }
}

/// Every link the «Вручную» form builds must survive the real backend parser unchanged, so a
/// typed-in server is imported exactly like a pasted one.
final class ManualServerLinkTests: XCTestCase {
    private let uuid = "11111111-1111-4111-8111-111111111111"
    private let pbk = "Y29udHJhY3QtdGVzdC1wdWJsaWMta2V5LTAwMDAwMDA"

    private func parse(_ draft: ManualServerDraft) throws -> [String: JSONValue] {
        let link = try XCTUnwrap(draft.link(), "problems: \(draft.problems())")
        return try ServerImport.parseServerText(link, prober: ManualLinkProber()).profile
    }

    private func outbound(_ profile: [String: JSONValue]) throws -> JSONValue {
        let cfg = try XCTUnwrap(profile["xrayConfig"]?.objectValue)
        return try XCTUnwrap(cfg["outbounds"]?.arrayValue?.first)
    }

    func testVlessRealityVisionRoundTrip() throws {
        var d = ManualServerDraft(kind: .vless)
        d.name = "Мой сервер #1"
        d.host = "Relay.Example.com"
        d.port = "8443"
        d.secret = uuid.uppercased()
        d.flow = "xtls-rprx-vision"
        d.sni = "www.example.com"
        d.realityPublicKey = pbk
        d.realityShortId = "0a1b"
        let profile = try parse(d)
        XCTAssertEqual(profile["name"]?.stringValue, "Мой сервер #1")
        XCTAssertEqual(profile["host"]?.stringValue, "relay.example.com")
        XCTAssertEqual(profile["port"]?.intValue, 8443)
        XCTAssertEqual(profile["security"]?.stringValue, "reality")
        XCTAssertEqual(profile["flow"]?.stringValue, "xtls-rprx-vision")
        let ob = try outbound(profile)
        XCTAssertEqual(ob["settings"]?["vnext"]?[0]?["users"]?[0]?["id"]?.stringValue, uuid)
        let reality = ob["streamSettings"]?["realitySettings"]
        XCTAssertEqual(reality?["publicKey"]?.stringValue, pbk)
        XCTAssertEqual(reality?["shortId"]?.stringValue, "0a1b")
        XCTAssertEqual(reality?["serverName"]?.stringValue, "www.example.com")
    }

    func testVlessTLSWebSocketWithPinRoundTrip() throws {
        var d = ManualServerDraft(kind: .vless)
        d.host = "203.0.113.10"
        d.secret = uuid
        d.security = .tls
        d.transport = "ws"
        d.sni = "cdn.example.com"
        d.path = "/ray path?x=1"
        d.hostHeader = "cdn.example.com"
        d.alpn = "h2,http/1.1"
        d.certPin = String(repeating: "ab", count: 32)
        let ob = try outbound(try parse(d))
        let stream = ob["streamSettings"]
        XCTAssertEqual(stream?["network"]?.stringValue, "ws")
        XCTAssertEqual(stream?["wsSettings"]?["path"]?.stringValue, "/ray path?x=1")
        XCTAssertEqual(stream?["tlsSettings"]?["serverName"]?.stringValue, "cdn.example.com")
        XCTAssertNotNil(stream?["tlsSettings"]?["pinnedPeerCertSha256"]?.stringValue)
        XCTAssertNil(stream?["tlsSettings"]?["allowInsecure"])
    }

    func testTrojanPasswordWithReservedCharactersRoundTrip() throws {
        var d = ManualServerDraft(kind: .trojan)
        d.host = "trojan.example.com"
        d.secret = "p@ss:w/rd+100%?#&="
        d.transport = "grpc"
        d.serviceName = "svc"
        let ob = try outbound(try parse(d))
        XCTAssertEqual(ob["settings"]?["servers"]?[0]?["password"]?.stringValue, "p@ss:w/rd+100%?#&=")
        XCTAssertEqual(ob["streamSettings"]?["grpcSettings"]?["serviceName"]?.stringValue, "svc")
    }

    func testShadowsocks2022RoundTrip() throws {
        var d = ManualServerDraft(kind: .shadowsocks)
        d.host = "ss.example.com"
        d.secret = "c2VjcmV0LWtleS0xNi1ieQ=="
        d.shadowsocksMethod = "2022-blake3-aes-128-gcm"
        d.name = "SS"
        let profile = try parse(d)
        XCTAssertEqual(profile["port"]?.intValue, 8388)
        let server = try outbound(profile)["settings"]?["servers"]?[0]
        XCTAssertEqual(server?["method"]?.stringValue, "2022-blake3-aes-128-gcm")
        XCTAssertEqual(server?["password"]?.stringValue, "c2VjcmV0LWtleS0xNi1ieQ==")
    }

    func testEveryShadowsocksMethodIsAcceptedByTheParser() throws {
        for method in ManualServerDraft.shadowsocksMethods {
            XCTAssertNotNil(ShadowsocksURIParser.methods[method], method)
        }
    }

    func testHysteria2ObfsAndHoppingRoundTrip() throws {
        var d = ManualServerDraft(kind: .hysteria2)
        d.host = "hy.example.com"
        d.secret = "auth token"
        d.obfsPassword = "o&b=f"
        d.hopRange = "20000-30000"
        d.sni = "hy.example.com"
        let profile = try parse(d)
        let stream = try outbound(profile)["streamSettings"]
        XCTAssertEqual(stream?["hysteriaSettings"]?["auth"]?.stringValue, "auth token")
        let masks = stream?["finalmask"]?["udp"]?.arrayValue ?? []
        XCTAssertEqual(masks.first?["settings"]?["password"]?.stringValue, "o&b=f")
        XCTAssertEqual(masks.last?["settings"]?["remotePorts"]?.stringValue, "20000-30000")
    }

    func testProblemsPointAtTheWrongField() {
        var d = ManualServerDraft(kind: .vless)
        XCTAssertTrue(d.problems().contains(.required(.host)))
        XCTAssertTrue(d.problems().contains(.required(.secret)))
        XCTAssertTrue(d.problems().contains(.required(.realityPublicKey)))
        XCTAssertNil(d.link())

        d.host = "bad host"
        d.port = "70000"
        d.secret = "not-a-uuid"
        d.realityPublicKey = "short"
        d.realityShortId = "xyz"
        let p = d.problems()
        XCTAssertTrue(p.contains(.invalid(.host)))
        XCTAssertTrue(p.contains(.invalid(.port)))
        XCTAssertTrue(p.contains(.invalid(.secret)))
        XCTAssertTrue(p.contains(.invalid(.realityPublicKey)))
        XCTAssertTrue(p.contains(.invalid(.realityShortId)))

        d.host = "2001:db8::1"
        XCTAssertTrue(d.problems().contains(.invalid(.host)), "IPv6 literals are refused: Nukero is IPv4-only")

        var t = ManualServerDraft(kind: .trojan)
        t.host = "example.com"; t.secret = "x"; t.security = .none
        XCTAssertTrue(t.problems().contains(.trojanNeedsEncryption))

        var v = ManualServerDraft(kind: .vless)
        v.host = "example.com"; v.secret = uuid; v.security = .tls; v.transport = "ws"; v.flow = "xtls-rprx-vision"
        XCTAssertTrue(v.problems().contains(.visionNeedsTCP))

        var h = ManualServerDraft(kind: .hysteria2)
        h.host = "example.com"; h.secret = "x"; h.hopRange = "1000-50000"
        XCTAssertTrue(h.problems().contains(.hopRangeTooWide))
        h.hopRange = "3000-2000"
        XCTAssertTrue(h.problems().contains(.invalid(.hopRange)))
    }
}
