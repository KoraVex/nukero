import BypassProbeCore
import Foundation
import ServerCore
import VPNGuardSchema
import XCTest

private struct MockHappProber: BypassProbing {
    func resolveHostIPv4(_ host: String) -> [String] { ["203.0.113.10"] }
    func physicalDefaultInterface() -> String? { "en0" }
}

final class HappLinkImportTests: XCTestCase {
    private let vless = "vless://11111111-1111-4111-8111-111111111111@203.0.113.10:443?security=tls&sni=example.com#%F0%9F%87%A9%F0%9F%87%AA%20Node"

    func testAddLinkUnwrapsRawAndPercentEncodedPayloads() {
        XCTAssertEqual(HappLink.parse("happ://add/https://panel.example.com/sub/abc"), .add(payload: "https://panel.example.com/sub/abc"))
        XCTAssertEqual(
            HappLink.parse("happ://add/https%3A%2F%2Fpanel.example.com%2Fsub%2Fabc"),
            .add(payload: "https://panel.example.com/sub/abc")
        )
        // A raw share link keeps its own escapes (emoji remark).
        XCTAssertEqual(HappLink.parse("  HAPP://add/\(vless)\n"), .add(payload: vless))
        XCTAssertEqual(HappLink.unwrapAdd("vless://x"), "vless://x")
    }

    func testRejectsNestedEmptyAndUnknownForms() {
        XCTAssertEqual(HappLink.parse("happ://add/happ://add/https://panel.example.com/sub"), .unsupported)
        XCTAssertEqual(HappLink.parse("happ://add/"), .unsupported)
        XCTAssertEqual(HappLink.parse("happ://add/not-a-link"), .unsupported)
        XCTAssertEqual(HappLink.parse("happ://something/else"), .unsupported)
        XCTAssertNil(HappLink.parse("https://example.com"))
    }

    func testEncryptedLinksAreNeverDecoded() {
        XCTAssertEqual(HappLink.parse("happ://crypt5/QUJDREVG"), .encrypted)
        XCTAssertEqual(HappLink.parse("happ://crypt4/QUJDREVG"), .encrypted)
        XCTAssertEqual(HappLink.parse("happ://crypto/QUJD"), .encrypted)
    }

    func testRoutingLinksDecodeBase64Variants() throws {
        let json = #"{"Name":"Test ✓","GlobalProxy":"true","DirectSites":["domain:example.ru"]}"#
        let std = Data(json.utf8).base64EncodedString()
        XCTAssertEqual(HappLink.parse("happ://routing/add/\(std)"), .routing(json: json, activate: false))
        XCTAssertEqual(HappLink.parse("happ://routing/onadd/\(std)"), .routing(json: json, activate: true))
        let urlSafe = std.replacingOccurrences(of: "+", with: "-").replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        XCTAssertEqual(HappLink.parse("happ://routing/add/\(urlSafe)"), .routing(json: json, activate: false))
        let percent = std.replacingOccurrences(of: "=", with: "%3D")
        XCTAssertEqual(HappLink.parse("happ://routing/onadd/\(percent)"), .routing(json: json, activate: true))
        XCTAssertEqual(HappLink.parse("happ://routing/off"), .routingOff)
        // Not JSON, or not base64 at all.
        XCTAssertEqual(HappLink.parse("happ://routing/add/\(Data("hello".utf8).base64EncodedString())"), .unsupported)
        XCTAssertEqual(HappLink.parse("happ://routing/add/!!!"), .unsupported)
    }

    func testOversizedLinkIsRefused() {
        let huge = "happ://routing/add/" + String(repeating: "A", count: HappLink.maxBytes + 1)
        XCTAssertEqual(HappLink.parse(huge), .unsupported)
    }

    func testServerImportUnwrapsAddLink() throws {
        let res = try ServerImport.parseServerText("happ://add/\(vless)", prober: MockHappProber())
        XCTAssertEqual(res.detectedFormat, ServerImport.formatVless)
        XCTAssertEqual(res.profile["host"]?.stringValue, "203.0.113.10")
    }

    func testServerImportExplainsNonServerHappLinks() {
        let cases = [
            "happ://add/https://panel.example.com/sub/abc": "sub-import",
            "happ://crypt5/QUJDREVG": "plain subscription URL",
            "happ://routing/off": "routing profile",
        ]
        for (link, expected) in cases {
            XCTAssertThrowsError(try ServerImport.parseServerText(link, prober: MockHappProber())) { error in
                XCTAssertTrue("\(error)".contains(expected), "\(link): \(error)")
            }
        }
    }

    func testSubscriptionImportAcceptsHappAddButNotEncrypted() throws {
        XCTAssertEqual(
            try SubscriptionCommands.unwrapHappSubscriptionURL("happ://add/https://panel.example.com/sub/abc"),
            "https://panel.example.com/sub/abc"
        )
        XCTAssertEqual(try SubscriptionCommands.unwrapHappSubscriptionURL("https://panel.example.com/sub"), "https://panel.example.com/sub")
        XCTAssertThrowsError(try SubscriptionCommands.unwrapHappSubscriptionURL("happ://crypt5/QUJD"))
        XCTAssertThrowsError(try SubscriptionCommands.unwrapHappSubscriptionURL("happ://routing/off"))
    }

    func testSubscriptionBodyWithHappRoutingLineStillImportsServers() throws {
        let routing = "happ://routing/onadd/" + Data(#"{"Name":"x","DirectSites":[]}"#.utf8).base64EncodedString()
        let parsed = try SubscriptionParser.parse(body: "\(routing)\n\(vless)\n", headers: [:], fallbackName: "Sub")
        XCTAssertEqual(parsed.links.count, 1)
    }
}
