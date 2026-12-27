import XCTest
@testable import NukeroApp

extension NukeroAppTests {
    func testClashConnectionHelpers() {
        let meta = ClashMetadata(
            network: "tcp",
            destinationIP: "1.1.1.1",
            destinationPort: "443",
            host: "api.anthropic.com",
            processPath: "/Applications/Claude.app/Contents/MacOS/Claude"
        )
        let conn = ClashConnection(
            id: "1",
            metadata: meta,
            upload: 100,
            download: 200,
            start: "2026-11-25T12:00:00Z",
            chains: ["xray-upstream"]
        )
        XCTAssertTrue(conn.isProxy)
        XCTAssertEqual(conn.processName, "Claude")
        XCTAssertEqual(conn.destinationDisplay, "api.anthropic.com:443")
    }

    func testClashConnectionSnapshotDecodesNullConnections() throws {
        let json = """
        {
          "downloadTotal": 1024,
          "uploadTotal": 256,
          "connections": null,
          "memory": 4096
        }
        """
        let snap = try JSONDecoder().decode(ClashConnectionSnapshot.self, from: Data(json.utf8))
        XCTAssertEqual(snap.downloadTotal, 1024)
        XCTAssertEqual(snap.uploadTotal, 256)
        XCTAssertTrue(snap.connections.isEmpty)
        XCTAssertEqual(snap.memory, 4096)
    }

    func testClashConnectionExplainChainFormatting() {
        let withRule = ClashConnection(
            id: "c1",
            metadata: ClashMetadata(network: "tcp", destinationIP: "1.1.1.1", destinationPort: "443", host: "claude.ai", dnsMode: "normal", processPath: "/Applications/Cursor.app/Contents/MacOS/Cursor"),
            upload: 100,
            download: 200,
            start: "2026-01-01T00:00:00Z",
            chains: ["xray-upstream"],
            rule: "DomainSuffix",
            rulePayload: "claude.ai"
        )
        XCTAssertEqual(withRule.ruleDisplay, "DomainSuffix: claude.ai")
        XCTAssertEqual(withRule.dnsDisplay, "normal")
        XCTAssertEqual(withRule.chainsDisplay, "xray-upstream")

        let finalConn = ClashConnection(
            id: "c2",
            metadata: ClashMetadata(network: "tcp", destinationIP: "8.8.8.8", destinationPort: "443", host: "example.org"),
            upload: 10,
            download: 20,
            start: "2026-01-01T00:00:00Z",
            chains: ["xray-upstream"],
            rule: "final",
            rulePayload: ""
        )
        XCTAssertEqual(finalConn.ruleDisplay, "final")
        XCTAssertEqual(finalConn.dnsDisplay, "—")
    }

    @MainActor
    func testTrafficAggregatorFiltersSearchesGroupsAndSorts() {
        let c1 = ClashConnection(
            id: "1",
            metadata: ClashMetadata(network: "tcp", destinationIP: "203.0.113.10", destinationPort: "443", host: "api.example.com", dnsMode: "normal", processPath: "/Applications/Google Chrome.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper"),
            upload: 100,
            download: 400,
            start: "2026-01-01T00:00:00Z",
            chains: ["xray-upstream"],
            rule: "DomainSuffix",
            rulePayload: "example.com"
        )
        let c2 = ClashConnection(
            id: "2",
            metadata: ClashMetadata(network: "tcp", destinationIP: "203.0.113.10", destinationPort: "443", host: "api.example.com", dnsMode: "normal", processPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"),
            upload: 50,
            download: 150,
            start: "2026-01-01T00:00:01Z",
            chains: ["xray-upstream"],
            rule: "DomainSuffix",
            rulePayload: "example.com"
        )
        let c3 = ClashConnection(
            id: "3",
            metadata: ClashMetadata(network: "tcp", destinationIP: "198.51.100.20", destinationPort: "8443", host: "mail.ru", dnsMode: "normal", processPath: "/Applications/Mail.app/Contents/MacOS/Mail"),
            upload: 300,
            download: 700,
            start: "2026-01-01T00:00:02Z",
            chains: ["direct"],
            rule: "DomainSuffix",
            rulePayload: "ru"
        )

        let allRes = TrafficAggregator.aggregate(connections: [c1, c2, c3], filter: .all, searchQuery: "")
        XCTAssertEqual(allRes.filtered.count, 3)
        XCTAssertEqual(allRes.grouped.count, 2)
        // c3 has 1000 bytes, c1+c2 has 700 bytes -> c3 sorted first
        XCTAssertEqual(allRes.grouped[0].destinationHost, "mail.ru")
        XCTAssertEqual(allRes.grouped[0].totalDownload, 700)
        XCTAssertEqual(allRes.grouped[1].destinationHost, "api.example.com")
        XCTAssertEqual(allRes.grouped[1].connectionCount, 2)
        XCTAssertEqual(allRes.grouped[1].totalDownload, 550)
        XCTAssertEqual(allRes.grouped[1].totalUpload, 150)

        let proxyRes = TrafficAggregator.aggregate(connections: [c1, c2, c3], filter: .proxy, searchQuery: "")
        XCTAssertEqual(proxyRes.filtered.map(\.id), ["1", "2"])

        let directRes = TrafficAggregator.aggregate(connections: [c1, c2, c3], filter: .direct, searchQuery: "")
        XCTAssertEqual(directRes.filtered.map(\.id), ["3"])

        let portSearch = TrafficAggregator.aggregate(connections: [c1, c2, c3], filter: .all, searchQuery: "8443")
        XCTAssertEqual(portSearch.filtered.map(\.id), ["3"])

        let ipSearch = TrafficAggregator.aggregate(connections: [c1, c2, c3], filter: .all, searchQuery: "203.0.113.10")
        XCTAssertEqual(ipSearch.filtered.map(\.id), ["1", "2"])
    }

    func testTrafficAggregatorAsyncAndBundledSpriteResource() async {
        XCTAssertNotNil(SakugaToggleSprites.spriteSheetURL(), "Bundled WebP sprite sheet must resolve via Bundle.module / Resources")

        let c1 = ClashConnection(
            id: "a1",
            metadata: ClashMetadata(network: "tcp", destinationIP: "203.0.113.10", destinationPort: "443", host: "openai.com", dnsMode: "normal", processPath: "/Applications/Cursor.app/Contents/MacOS/Cursor"),
            upload: 256,
            download: 1024,
            start: "2026-01-01T00:00:00Z",
            chains: ["xray-upstream"],
            rule: "DomainSuffix",
            rulePayload: "openai.com"
        )
        let res = await TrafficAggregator.aggregateAsync(connections: [c1], filter: .proxy, searchQuery: "openai")
        XCTAssertEqual(res.filtered.count, 1)
        XCTAssertEqual(res.grouped.count, 1)
        XCTAssertEqual(res.grouped[0].processName, "Cursor")
    }
}
