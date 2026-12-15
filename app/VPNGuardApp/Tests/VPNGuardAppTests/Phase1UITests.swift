import Foundation
@testable import VPNGuardApp
import VPNGuardSchema
import XCTest

final class Phase1UITests: XCTestCase {
    private func makeServer(
        id: String,
        name: String,
        host: String = "203.0.113.10",
        proto: String = "vless",
        transport: String = "tcp",
        subId: String? = nil,
        isActive: Bool = false
    ) -> ServerProfile {
        ServerProfile(
            id: id,
            name: name,
            protocol: proto,
            host: host,
            port: 443,
            transport: transport,
            security: "tls",
            isActive: isActive,
            subscriptionId: subId
        )
    }

    func testServerSortingByLatencyNameAndManual() {
        let s1 = makeServer(id: "1", name: "Zulu")
        let s2 = makeServer(id: "2", name: "Alpha")
        let s3 = makeServer(id: "3", name: "Mike")
        let s4 = makeServer(id: "4", name: "Bravo")

        let latencies: [String: ServerPingResult] = [
            "1": ServerPingResult(id: "1", name: "Zulu", host: "h", ip: "1.1.1.1", port: 443, latencyMs: 120, reachable: true, error: nil),
            "2": ServerPingResult(id: "2", name: "Alpha", host: "h", ip: "1.1.1.1", port: 443, latencyMs: nil, reachable: false, error: "timeout"),
            "3": ServerPingResult(id: "3", name: "Mike", host: "h", ip: "1.1.1.1", port: 443, latencyMs: 45, reachable: true, error: nil),
            // "4" has no ping data
        ]

        // Manual preserves order
        XCTAssertEqual(ServerListSorting.sort([s1, s2, s3, s4], mode: .manual, latencies: latencies).map(\.id), ["1", "2", "3", "4"])

        // Latency: reachable asc (3: 45ms, 1: 120ms), then no data (4), then unreachable (2)
        XCTAssertEqual(ServerListSorting.sort([s1, s2, s3, s4], mode: .latencyAsc, latencies: latencies).map(\.id), ["3", "1", "4", "2"])

        // Name asc
        XCTAssertEqual(ServerListSorting.sort([s1, s2, s3, s4], mode: .nameAsc, latencies: latencies).map(\.id), ["2", "4", "3", "1"])

        // Fastest
        XCTAssertEqual(ServerListSorting.fastestServer(in: [s1, s2, s3, s4], latencies: latencies)?.id, "3")
    }

    func testServerFilteringMatchesAllFieldsAndSubscriptionName() {
        let s1 = makeServer(id: "1", name: "DE Frankfurt", host: "de.example.com", proto: "vless", transport: "xhttp", subId: "sub1")
        let s2 = makeServer(id: "2", name: "US NewYork", host: "203.0.113.20", proto: "socks", transport: "tcp", subId: nil)
        let subNames = ["sub1": "NordicPanel"]

        XCTAssertEqual(ServerListSorting.filter([s1, s2], query: "frankfurt", subscriptionNames: subNames).map(\.id), ["1"])
        XCTAssertEqual(ServerListSorting.filter([s1, s2], query: "203.0.113.20", subscriptionNames: subNames).map(\.id), ["2"])
        XCTAssertEqual(ServerListSorting.filter([s1, s2], query: "socks", subscriptionNames: subNames).map(\.id), ["2"])
        XCTAssertEqual(ServerListSorting.filter([s1, s2], query: "xhttp", subscriptionNames: subNames).map(\.id), ["1"])
        XCTAssertEqual(ServerListSorting.filter([s1, s2], query: "nordic", subscriptionNames: subNames).map(\.id), ["1"])
    }

    func testClipboardImportClassifier() {
        XCTAssertEqual(
            ClipboardImportClassifier.classify("vless://11111111-1111-4111-8111-111111111111@203.0.113.10:443"),
            .server("vless://11111111-1111-4111-8111-111111111111@203.0.113.10:443")
        )
        XCTAssertEqual(
            ClipboardImportClassifier.classify("socks5://user:pass@203.0.113.10:1080"),
            .server("socks5://user:pass@203.0.113.10:1080")
        )
        XCTAssertEqual(
            ClipboardImportClassifier.classify("[Interface]\nPrivateKey = abc"),
            .server("[Interface]\nPrivateKey = abc")
        )
        XCTAssertEqual(
            ClipboardImportClassifier.classify("{\"outbounds\":[]}"),
            .server("{\"outbounds\":[]}")
        )
        XCTAssertEqual(
            ClipboardImportClassifier.classify("https://panel.example.com/sub/abc123"),
            .subscription("https://panel.example.com/sub/abc123")
        )
        XCTAssertEqual(
            ClipboardImportClassifier.classify("http://user:pass@203.0.113.10:8080"),
            .httpProxyWithWarning("http://user:pass@203.0.113.10:8080")
        )
        XCTAssertEqual(
            ClipboardImportClassifier.classify("http://203.0.113.10:3128"),
            .httpProxyWithWarning("http://203.0.113.10:3128")
        )
        // Regular web page http:// URL with path -> ambiguous
        XCTAssertEqual(
            ClipboardImportClassifier.classify("http://example.com/article"),
            .ambiguous("http://example.com/article")
        )
        XCTAssertEqual(
            ClipboardImportClassifier.classify("hello world"),
            .ambiguous("hello world")
        )
    }
}
