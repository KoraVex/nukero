import BypassProbeCore
import CoreRuntime
import Foundation
import ServerCore
import StateCore
import VPNGuardSchema
import XCTest

private struct MockPhase1Prober: BypassProbing {
    var ips: [String] = ["203.0.113.10"]
    func resolveHostIPv4(_ host: String) -> [String] {
        if host == "priv.example.com" { return ["192.168.1.1"] }
        return ips
    }
    func physicalDefaultInterface() -> String? { "en0" }
}

final class Phase1ServerTests: XCTestCase {
    func testVlessEncryptionValidationAndRedaction() throws {
        // Empty / none
        XCTAssertEqual(try VlessURIParser.validateEncryption(""), "none")
        XCTAssertEqual(try VlessURIParser.validateEncryption("none"), "none")

        // Valid X25519 / ML-KEM-768 format (synthetic ~1.6 KiB base64url key)
        let syntheticPQKey = String(repeating: "AbCdEfGhIjKlMnOpQrStUvWxYz0123456789_-", count: 42)
        let pqEnc = "mlkem768x25519plus.native.0rtt.\(syntheticPQKey)"
        XCTAssertGreaterThan(pqEnc.count, 1500)
        XCTAssertEqual(try VlessURIParser.validateEncryption(pqEnc), pqEnc)

        let uri = "vless://11111111-1111-4111-8111-111111111111@203.0.113.10:443?security=tls&sni=example.com&encryption=\(pqEnc)#PQNode"
        let profile = try VlessURIParser.parse(uri, prober: MockPhase1Prober())
        XCTAssertTrue(ServerImport.hasVlessEncryption(profile))

        let pub = ServerImport.publicServerView(profile: profile, activeId: "", insecure: false)
        XCTAssertEqual(pub["vlessEncryption"]?.boolValue, true)
        let pubJSON = String(decoding: try JSONValue.object(pub).encodeData(), as: UTF8.self)
        XCTAssertFalse(pubJSON.contains(syntheticPQKey))

        // SecretRedactor redacts non-none encryption in query & JSON, leaves none intact
        let redactedQuery = SecretRedactor.redact("GET /?encryption=\(pqEnc)&other=1")
        XCTAssertFalse(redactedQuery.contains(syntheticPQKey))
        XCTAssertTrue(redactedQuery.contains("encryption=[REDACTED]"))
        XCTAssertTrue(SecretRedactor.redact("GET /?encryption=none&other=1").contains("encryption=none"))

        let redactedJSON = SecretRedactor.redact(#"{"encryption": "\#(pqEnc)"}"#)
        XCTAssertFalse(redactedJSON.contains(syntheticPQKey))
        XCTAssertTrue(SecretRedactor.redact(#"{"encryption": "none"}"#).contains(#""encryption": "none""#))

        // Invalid formats must throw cleanly (never reach xray panic)
        for bad in [
            "broken",
            "mlkem768x25519plus.native.0rtt.short",
            "mlkem768x25519plus.unknownmode.0rtt.\(syntheticPQKey)",
            "mlkem768x25519plus.native.0rtt.bad!char\(syntheticPQKey)",
            "mlkem768x25519plus.native.0rtt." + String(repeating: "a", count: 5000),
        ] {
            XCTAssertThrowsError(try VlessURIParser.validateEncryption(bad), "Should reject \(bad.prefix(40))")
        }

        // If vpnguard-xray is installed on the host, test real `xray vlessenc` key through `run -test`
        let xrayBin = "/usr/local/libexec/vpnguard-xray"
        if FileManager.default.isExecutableFile(atPath: xrayBin) {
            let gen = BoundedProcess().run(xrayBin, ["vlessenc"], timeout: 5)
            if gen.succeeded,
               let line = gen.stdout.split(whereSeparator: \.isNewline).last(where: { $0.contains("\"encryption\":") }),
               let start = line.range(of: "mlkem768x25519plus."),
               let end = line[start.lowerBound...].firstIndex(of: "\"") {
                let realEnc = String(line[start.lowerBound..<end])
                let validated = try VlessURIParser.validateEncryption(realEnc)
                let realURI = "vless://11111111-1111-4111-8111-111111111111@203.0.113.10:443?security=none&encryption=\(validated)#RealPQ"
                let realProfile = try VlessURIParser.parse(realURI, prober: MockPhase1Prober())
                let cfg = try XCTUnwrap(realProfile["xrayConfig"]?.objectValue)
                let check = XrayConfigBuilder.validateConfig(cfg)
                XCTAssertTrue(check.ok, "xray run -test failed on real PQ key: \(check.message)")
            }
        }
    }

    func testSocks5AndHTTPParsingSSRFAnd2HopChaining() throws {
        let prober = MockPhase1Prober(ips: ["203.0.113.50"])

        // Plain socks5 with user:pass
        let socksRes = try ServerImport.parseServerText("socks5://alice:s3cr3t@203.0.113.50:1080#SocksExit", prober: prober)
        XCTAssertEqual(socksRes.detectedFormat, ServerImport.formatSocks)
        XCTAssertEqual(socksRes.profile["protocol"]?.stringValue, "socks")
        XCTAssertEqual(socksRes.profile["host"]?.stringValue, "203.0.113.50")
        XCTAssertEqual(socksRes.profile["port"]?.intValue, 1080)

        let socksCfg = try XCTUnwrap(socksRes.profile["xrayConfig"]?.objectValue)
        let ep = RelayEndpointResolver.extractXrayEndpoint(socksCfg)
        XCTAssertEqual(ep.address, "203.0.113.50")
        XCTAssertEqual(ep.port, 1080)

        // Base64 userinfo socks://
        let b64Cred = Data("bob:pass123".utf8).base64EncodedString()
        let socksB64 = try SocksURIParser.parse("socks://\(b64Cred)@203.0.113.50:1081#B64Socks", prober: prober)
        XCTAssertEqual(socksB64["port"]?.intValue, 1081)
        let fp1 = SubscriptionParser.serverFingerprint(socksRes.profile)
        let fp2 = SubscriptionParser.serverFingerprint(socksB64)
        XCTAssertNotEqual(fp1, fp2)

        // HTTP proxy
        let httpRes = try ServerImport.parseServerText("http://203.0.113.50:8080#HttpExit", prober: prober)
        XCTAssertEqual(httpRes.detectedFormat, ServerImport.formatHTTP)
        XCTAssertEqual(httpRes.profile["protocol"]?.stringValue, "http")

        // SSRF rejections
        for bad in [
            "socks5://127.0.0.1:1080",
            "socks5://192.168.1.1:1080",
            "socks5://10.0.0.1:1080",
            "socks5://100.64.0.1:1080",
            "socks5://localhost:1080",
            "socks5://printer.local:1080",
            "socks5://priv.example.com:1080",
            "http://169.254.169.254:8080",
        ] {
            XCTAssertThrowsError(try SocksURIParser.parse(bad, prober: prober), "Should reject SSRF proxy \(bad)")
        }

        // 2-hop chaining: SOCKS5 exit behind VLESS entry relay -> PF egress pins to VLESS entry!
        let vlessRelay = try VlessURIParser.parse(
            "vless://11111111-1111-4111-8111-111111111111@203.0.113.10:443?security=tls&sni=entry.example.com#EntryRelay",
            prober: MockPhase1Prober(ips: ["203.0.113.10"])
        )
        let relayCfg = try XCTUnwrap(vlessRelay["xrayConfig"]?.objectValue)
        let chained = try XrayConfigBuilder.buildChainedConfig(exitConfig: socksCfg, relayConfig: relayCfg)
        let chainedEp = RelayEndpointResolver.extractXrayEndpoint(chained)
        XCTAssertEqual(chainedEp.address, "203.0.113.10")
        XCTAssertEqual(chainedEp.port, 443)

        // SecretRedactor redacts socks5:// and http://user:pass@
        XCTAssertFalse(SecretRedactor.redact("socks5://alice:s3cr3t@203.0.113.50:1080").contains("s3cr3t"))
        XCTAssertFalse(SecretRedactor.redact("http://alice:s3cr3t@203.0.113.50:8080").contains("s3cr3t"))
    }
}
