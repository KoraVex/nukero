import XCTest
@testable import VPNGuardApp

@MainActor
final class ServerRelayChainTests: XCTestCase {
    func testServerProfileDecodesRelayFieldsAndDefaultsToNil() throws {
        let withRelay = """
        {
          "id": "exit-1",
          "name": "DE Exit",
          "protocol": "vless",
          "host": "198.51.100.20",
          "port": 443,
          "transport": "tcp",
          "security": "reality",
          "allowInsecure": false,
          "isActive": true,
          "engine": "xray",
          "relayServerId": "relay-1",
          "relayServerName": "RU Relay"
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(ServerProfile.self, from: withRelay)
        XCTAssertEqual(decoded.relayServerId, "relay-1")
        XCTAssertEqual(decoded.relayServerName, "RU Relay")

        let legacy = """
        {
          "id": "legacy-1",
          "name": "Legacy",
          "protocol": "vless",
          "host": "203.0.113.10",
          "port": 443,
          "transport": "tcp",
          "security": "tls"
        }
        """.data(using: .utf8)!
        let legacyDecoded = try JSONDecoder().decode(ServerProfile.self, from: legacy)
        XCTAssertNil(legacyDecoded.relayServerId)
        XCTAssertNil(legacyDecoded.relayServerName)
    }

    func testRelayCandidatesExcludeSelfAwgChainedAndUsedRelays() {
        let controller = ServerFailoverController(
            onToast: { _, _ in },
            onAdvanceEpoch: { 1 },
            onCurrentEpoch: { 1 },
            onRefreshStatus: { _, _ in },
            onReloadRules: {},
            onNeedEnvSnapshot: {
                .init(
                    isProtectionActive: false,
                    isTogglingPower: false,
                    isTogglingPause: false,
                    isUpdatingApp: false,
                    wakeGraceUntil: nil
                )
            }
        )

        let relay = ServerProfile(id: "relay-1", name: "RU Relay", protocol: "vless", host: "203.0.113.10", port: 443, transport: "tcp", security: "reality", engine: "xray")
        let exit = ServerProfile(id: "exit-1", name: "DE Exit", protocol: "vless", host: "198.51.100.20", port: 443, transport: "tcp", security: "reality", engine: "xray", relayServerId: "relay-1", relayServerName: "RU Relay")
        let spare = ServerProfile(id: "spare-1", name: "US Spare", protocol: "vless", host: "198.51.100.30", port: 443, transport: "xhttp", security: "tls", engine: "xray")
        let awg = ServerProfile(id: "awg-1", name: "DE AWG", protocol: "amneziawg", host: "198.51.100.20", port: 443, transport: "udp", security: "awg", engine: "awg")

        controller.servers = [relay, exit, spare, awg]

        // Exit server can choose unchained Xray servers (relay-1 or spare-1), never AWG or itself.
        XCTAssertEqual(controller.relayCandidates(for: exit).map(\.id), ["relay-1", "spare-1"])
        // Spare server cannot chain through exit-1 (already chained) or awg-1.
        XCTAssertEqual(controller.relayCandidates(for: spare).map(\.id), ["relay-1"])
        // Relay server is already used by exit-1, so it cannot itself become chained (no 2-hop chains).
        XCTAssertTrue(controller.relayCandidates(for: relay).isEmpty)
        // AWG servers do not support Xray relay chaining.
        XCTAssertTrue(controller.relayCandidates(for: awg).isEmpty)
    }
}
