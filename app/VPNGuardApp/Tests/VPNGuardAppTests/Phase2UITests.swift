import Foundation
@testable import VPNGuardApp
import VPNGuardSchema
import XCTest

final class Phase2UITests: XCTestCase {
    func testDeepLinkParserValidatesAndRejectsControlVerbs() {
        // Valid subscription import
        let subURL = URL(string: "vpnguard://import/https://panel.example.com/sub/token123")!
        if case .subscription(let url, let host) = DeepLinkParser.parse(subURL) {
            XCTAssertEqual(url, "https://panel.example.com/sub/token123")
            XCTAssertEqual(host, "panel.example.com")
        } else {
            XCTFail("Expected subscription deep link")
        }

        // Valid vless add via query param
        let vless = "vless://11111111-1111-4111-8111-111111111111@203.0.113.10:443?security=tls"
        let encoded = vless.addingPercentEncoding(withAllowedCharacters: .urlQueryAllowed)!
        let addURL = URL(string: "vpnguard://add?url=\(encoded)")!
        if case .server(let payload, let fmt, let host) = DeepLinkParser.parse(addURL) {
            XCTAssertEqual(payload, vless)
            XCTAssertEqual(fmt, .vless)
            XCTAssertEqual(host, "203.0.113.10")
        } else {
            XCTFail("Expected server deep link")
        }

        // Security: NEVER allow on/off/activate
        for forbidden in [
            "vpnguard://on",
            "vpnguard://off",
            "vpnguard://activate/123",
            "vpnguard://import/http://insecure.example.com/sub",
        ] {
            XCTAssertNil(DeepLinkParser.parse(URL(string: forbidden)!), "Must reject \(forbidden)")
        }

        // Bidi stripping
        XCTAssertEqual(DeepLinkParser.stripBidi("abc\u{202E}def\u{2066}ghi"), "abcdefghi")

        // > 16 KiB rejected
        let huge = "vpnguard://import/https://example.com/" + String(repeating: "a", count: 17_000)
        XCTAssertNil(DeepLinkParser.parse(URL(string: huge)!))
    }

    func testQRCodeGeneratorThresholds() {
        XCTAssertNil(QRCodeGenerator.correctionLevel(for: ""))
        XCTAssertEqual(QRCodeGenerator.correctionLevel(for: String(repeating: "a", count: 1200)), .M)
        XCTAssertEqual(QRCodeGenerator.correctionLevel(for: String(repeating: "a", count: 1201)), .L)
        XCTAssertEqual(QRCodeGenerator.correctionLevel(for: String(repeating: "a", count: 2200)), .L)
        XCTAssertNil(QRCodeGenerator.correctionLevel(for: String(repeating: "a", count: 2201)))
        XCTAssertNotNil(QRCodeGenerator.generate(from: "vless://11111111-1111-4111-8111-111111111111@203.0.113.10:443"))
        XCTAssertNil(QRCodeGenerator.generate(from: String(repeating: "a", count: 2300)))
    }
}
