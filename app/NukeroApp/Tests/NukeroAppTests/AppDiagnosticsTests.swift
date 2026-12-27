import XCTest
@testable import NukeroApp

extension NukeroAppTests {
    func testDiagnosticsSnapshotDecoding() throws {
        let jsonWithoutNetwatch = """
        {
          "generatedAt": "2026-11-25T18:00:00Z",
          "logs": { "singbox": "ok", "xray": "ok", "pf": "ok" },
          "system": { "pfRules": "pass", "dns": "nameserver", "utun": "utun99" }
        }
        """
        let snapLegacy = try JSONDecoder().decode(DiagnosticsLogsSnapshot.self, from: Data(jsonWithoutNetwatch.utf8))
        XCTAssertEqual(snapLegacy.logs.singbox, "ok")
        XCTAssertNil(snapLegacy.logs.netwatch)
        XCTAssertEqual(snapLegacy.system.utun, "utun99")

        let jsonWithNetwatch = """
        {
          "generatedAt": "2026-11-25T18:05:00Z",
          "logs": { "singbox": "ok", "xray": "ok", "pf": "ok", "netwatch": "netwatch started" },
          "system": { "pfRules": "pass", "dns": "nameserver", "utun": "utun99" }
        }
        """
        let snap = try JSONDecoder().decode(DiagnosticsLogsSnapshot.self, from: Data(jsonWithNetwatch.utf8))
        XCTAssertEqual(snap.logs.netwatch, "netwatch started")
    }

    func testAuditReportDecodesFourStateAndLegacyJSON() throws {
        let newJson = """
        {
          "passed": false,
          "total": 4,
          "passedCount": 1,
          "degradedCount": 1,
          "unknownCount": 1,
          "failedCount": 1,
          "tests": [
            {"id": 1, "name": "PF", "passed": true, "status": "pass", "details": "ok"},
            {"id": 2, "name": "NetWatch", "passed": false, "status": "degraded", "details": "offline"},
            {"id": 3, "name": "TUN", "passed": false, "status": "unknown", "details": "skipped"},
            {"id": 4, "name": "Leak", "passed": false, "status": "fail", "details": "escaped"}
          ]
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(AuditReport.self, from: newJson)
        XCTAssertEqual(decoded.degradedCount, 1)
        XCTAssertEqual(decoded.unknownCount, 1)
        XCTAssertEqual(decoded.failedCount, 1)
        XCTAssertEqual(decoded.tests.map(\.status), [.pass, .degraded, .unknown, .fail])

        let legacyJson = """
        {
          "passed": false,
          "total": 2,
          "passedCount": 1,
          "failedCount": 1,
          "tests": [
            {"id": 1, "name": "PF", "passed": true, "details": "ok"},
            {"id": 2, "name": "TUN", "passed": false, "details": "bad"}
          ]
        }
        """.data(using: .utf8)!
        let legacy = try JSONDecoder().decode(AuditReport.self, from: legacyJson)
        XCTAssertEqual(legacy.tests.map(\.status), [.pass, .fail])
    }

    func testDiagnosticsSupportReportMasksAllSecretsAndServerAddresses() throws {
        let statusJSON = """
        {
          "isProtectionOn": true,
          "pfEnabled": true,
          "pfRulesCount": 24,
          "pfBlockedPackets": 7,
          "xrayRunning": {"running": true, "pid": 111},
          "singboxRunning": {"running": true, "pid": 222},
          "utunInterface": "utun99",
          "clashApiSecret": "super-secret-clash-token-9876543210",
          "activeServerName": "SecretProdNode",
          "relayIp": "203.0.113.42"
        }
        """
        let status = try JSONDecoder().decode(SystemStatus.self, from: Data(statusJSON.utf8))
        let srv1 = ServerProfile(
            id: "11111111-1111-4111-8111-111111111111",
            name: "SecretProdNode",
            protocol: "vless",
            host: "relay.example.com",
            port: 443,
            transport: "tcp",
            security: "reality",
            sni: "sni.example.com"
        )
        let srv2 = ServerProfile(
            id: "22222222-2222-4222-8222-222222222222",
            name: "BackupWG",
            protocol: "amneziawg",
            host: "203.0.113.99",
            port: 51820,
            transport: "udp",
            security: "amneziawg"
        )
        let logsJSON = """
        {
          "generatedAt": "2026-12-14T12:00:00Z",
          "logs": {
            "singbox": "connect SecretProdNode /Users/testOwner/Desktop SNI.EXAMPLE.COM relay.example.com 203.0.113.42 secret=super-secret-clash-token-9876543210",
            "xray": "link vless://aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee@relay.example.com:443?pbk=REALITYKEY",
            "awg": "PrivateKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=\\nvpn://0000ABCD1234",
            "pf": "sub https://panel.example.com/sub/my-private-sub-token-xyz",
            "netwatch": "SSID: HomeWiFi5G\\ninet 192.168.1.45"
          },
          "system": {
            "pfRules": "pass out to 203.0.113.42",
            "dns": "nameserver[0] : 192.168.1.1",
            "utun": "inet 172.19.0.1 --> 172.19.0.2"
          }
        }
        """
        let logs = try JSONDecoder().decode(DiagnosticsLogsSnapshot.self, from: Data(logsJSON.utf8))

        let report = DiagnosticsSupportReport.build(.init(
            appVersion: "4.1.0",
            macOSVersion: "Version 15.0",
            architecture: "arm64",
            transportKind: "sudoCLI",
            generatedAt: "2026-12-14T12:00:00Z",
            isProtectionActive: true,
            status: status,
            servers: [srv1, srv2],
            auditReport: nil,
            logsSnapshot: logs
        ))

        for forbidden in [
            "super-secret-clash-token-9876543210",
            "relay.example.com",
            "203.0.113.42",
            "203.0.113.99",
            "SecretProdNode",
            "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
            "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
            "0000ABCD1234",
            "my-private-sub-token-xyz",
            "HomeWiFi5G",
            "192.168.1.45", "testOwner", "SNI.EXAMPLE.COM", "192.168.1.1", "172.19.0.2",
        ] {
            XCTAssertFalse(report.contains(forbidden), "Support report leaked sensitive value: \(forbidden)")
        }
        XCTAssertTrue(report.contains("<server-1>"))
        XCTAssertTrue(report.contains("Configured Servers:** 2 (amneziawg=1, vless=1)"))
        XCTAssertTrue(report.contains("inet <local-ip>"))
        XCTAssertTrue(report.contains("<redacted-ssid>"))
    }

    func testSupportReportExportsAuditStatusesNotDetails() throws {
        let status = try JSONDecoder().decode(SystemStatus.self, from: Data(#"{"isProtectionOn":true,"pfEnabled":true,"pfRulesCount":1,"pfBlockedPackets":0,"xrayRunning":{"running":true,"pid":1},"singboxRunning":{"running":true,"pid":2},"utunInterface":"utun99"}"#.utf8))
        let items = [
            AuditTestItem(id: 11, name: "11. Egress", passed: false, status: .unknown,
                          details: "Exit 203.0.113.7 / 2001:db8::7 observed"),
            AuditTestItem(id: 6, name: "6. Direct IPv4", passed: true, status: .pass, details: "BLOCKED 198.51.100.9"),
        ]
        let audit = AuditReport(passed: false, total: 2, passedCount: 1, degradedCount: 0, unknownCount: 1, failedCount: 0, tests: items)
        let report = DiagnosticsSupportReport.build(.init(
            appVersion: "1", macOSVersion: "15", architecture: "arm64", transportKind: "sudoCLI",
            generatedAt: "2026-12-14T12:00:00Z", isProtectionActive: true, status: status,
            servers: [], auditReport: audit, logsSnapshot: nil
        ))
        for forbidden in ["203.0.113.7", "2001:db8::7", "198.51.100.9", "observed"] {
            XCTAssertFalse(report.contains(forbidden), forbidden)
        }
        XCTAssertTrue(report.contains("UNKNOWN"))
        XCTAssertTrue(report.contains("PASS"))
    }
}
