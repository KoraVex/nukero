import XCTest
@testable import NukeroApp

final class AmneziaWGAppTests: XCTestCase {

    /// UI text is pinned to Russian (the source language) so the machine's language never matters.
    override class func setUp() {
        super.setUp()
        L10n.overrideForTesting("ru")
    }
    private func profile(_ id: String, protocol proto: String = "vless", transport: String = "tcp", security: String = "reality",
                         engine: String? = nil, isActive: Bool = false) -> ServerProfile {
        ServerProfile(id: id, name: id, protocol: proto, host: "203.0.113.\(id.hashValue.magnitude % 200 + 1)", port: 443,
                      transport: transport, security: security, isActive: isActive, engine: engine)
    }

    // MARK: Status decoding

    func testStatusWithoutUpstreamKeepsXrayBehaviour() throws {
        let json = """
        {"isProtectionOn": true, "pfEnabled": true, "pfRulesCount": 1, "pfBlockedPackets": 0,
         "xrayRunning": {"running": true, "pid": 11, "gid": 889, "user": "_nukero_proxy"},
         "singboxRunning": {"running": true, "pid": 12}}
        """
        let status = try JSONDecoder().decode(SystemStatus.self, from: Data(json.utf8))
        XCTAssertNil(status.upstream)
        XCTAssertEqual(status.upstreamEngine, .xray)
        XCTAssertEqual(status.upstreamProcess, status.xrayRunning)
        XCTAssertEqual(status.upstreamProcess.gid, "889")
    }

    func testStatusWithAwgUpstreamDecodes() throws {
        let json = """
        {"isProtectionOn": true, "pfEnabled": true, "pfRulesCount": 1, "pfBlockedPackets": 0,
         "xrayRunning": {"running": false},
         "singboxRunning": {"running": true, "pid": 12},
         "upstream": {"engine": "awg", "running": true, "pid": 31, "user": "_nukero_proxy",
                      "gid": "nukero-proxy", "lastHandshakeAgeSec": 95}}
        """
        let status = try JSONDecoder().decode(SystemStatus.self, from: Data(json.utf8))
        XCTAssertEqual(status.upstreamEngine, .amneziaWG)
        XCTAssertEqual(status.upstreamProcess, DaemonProcessInfo(running: true, pid: 31, gid: "nukero-proxy", user: "_nukero_proxy"))
        XCTAssertEqual(status.upstream?.summary, "AmneziaWG · последнее рукопожатие 1 мин назад")
        XCTAssertFalse(status.upstream?.isHandshakeStale ?? true)
    }

    func testMalformedUpstreamBlockDoesNotBreakStatus() throws {
        let json = """
        {"isProtectionOn": false, "pfEnabled": false, "pfRulesCount": 0, "pfBlockedPackets": 0,
         "xrayRunning": {"running": false}, "singboxRunning": {"running": false},
         "upstream": "garbage"}
        """
        let status = try JSONDecoder().decode(SystemStatus.self, from: Data(json.utf8))
        XCTAssertNil(status.upstream)
        XCTAssertEqual(status.upstreamEngine, .xray)
    }

    func testHandshakeStaleness() {
        let bound = UpstreamEngineStatus.handshakeFreshSeconds
        XCTAssertFalse(UpstreamEngineStatus(engine: "awg", running: true, lastHandshakeAgeSec: bound).isHandshakeStale)
        XCTAssertTrue(UpstreamEngineStatus(engine: "awg", running: true, lastHandshakeAgeSec: bound + 1).isHandshakeStale)
        XCTAssertTrue(UpstreamEngineStatus(engine: "awg", running: true, lastHandshakeAgeSec: nil).isHandshakeStale)
        // A stopped daemon is reported by `running`, not as a stale session.
        XCTAssertFalse(UpstreamEngineStatus(engine: "awg", running: false).isHandshakeStale)
        XCTAssertFalse(UpstreamEngineStatus(engine: "xray", running: true).isHandshakeStale)
        XCTAssertNil(UpstreamEngineStatus(engine: "xray", running: true).handshakeDescription)
        XCTAssertEqual(UpstreamEngineStatus(engine: "awg", running: true).handshakeDescription, "рукопожатия ещё не было")
        XCTAssertEqual(UpstreamEngineStatus(engine: "future-engine", running: true).kind, .xray)
    }

    func testAgeFormatting() {
        XCTAssertEqual(VGFormatters.formatAgeAgo(seconds: -3), "только что")
        XCTAssertEqual(VGFormatters.formatAgeAgo(seconds: 12), "12 с назад")
        XCTAssertEqual(VGFormatters.formatAgeAgo(seconds: 60), "1 мин назад")
        XCTAssertEqual(VGFormatters.formatAgeAgo(seconds: 7300), "2 ч назад")
    }

    // MARK: Server models

    func testServerProfileDecodesEngineAndProtocolDisplay() throws {
        let json = """
        [{"id": "a", "name": "AWG", "protocol": "amneziawg", "host": "203.0.113.7", "port": 51820,
          "transport": "udp", "security": "awg", "allowInsecure": false, "isActive": true, "engine": "awg"},
         {"id": "b", "name": "Legacy", "protocol": "vless", "host": "example.com", "port": 443,
          "transport": "xhttp", "security": "tls"}]
        """
        let servers = try JSONDecoder().decode([ServerProfile].self, from: Data(json.utf8))
        XCTAssertTrue(servers[0].isAmneziaWG)
        XCTAssertEqual(servers[0].protocolDisplay, "AmneziaWG 3.1 · UDP")
        XCTAssertFalse(servers[1].isAmneziaWG)
        XCTAssertNil(servers[1].engine)
        XCTAssertEqual(servers[1].protocolDisplay, "VLESS · XHTTP/TLS")
    }

    func testProtocolDisplayVariants() {
        XCTAssertEqual(profile("r", transport: "tcp", security: "reality").protocolDisplay, "VLESS · Reality")
        XCTAssertEqual(profile("x", transport: "xhttp", security: "reality").protocolDisplay, "VLESS · XHTTP/Reality")
        XCTAssertEqual(profile("n", transport: "ws", security: "none").protocolDisplay, "VLESS · WS")
        // Protocol alone marks AmneziaWG even when an older backend sends no `engine`.
        XCTAssertTrue(profile("w", protocol: "amneziawg", transport: "udp", security: "awg").isAmneziaWG)
        XCTAssertEqual(profile("e", engine: "awg").engineKind, .amneziaWG)
    }

    func testImportFormatDetection() {
        XCTAssertEqual(ServerImportFormat.detect("  vless://00000000-0000-4000-8000-000000000000@example.com:443"), .vless)
        XCTAssertEqual(ServerImportFormat.detect("VPN://AAAA"), .amneziaKey)
        XCTAssertEqual(ServerImportFormat.detect("{\"outbounds\": []}"), .xrayJSON)
        XCTAssertEqual(ServerImportFormat.detect("# exported\n\n[Interface]\nAddress = 10.8.0.2/32"), .amneziaWGConf)
        XCTAssertEqual(ServerImportFormat.detect("Address = 10.8.0.2/32\n[Interface]"), .unknown)
        XCTAssertEqual(ServerImportFormat.detect("[Peer]\nEndpoint = 203.0.113.7:51820"), .unknown)
        XCTAssertEqual(ServerImportFormat.detect("trojan://x@example.com:443"), .trojan)
        XCTAssertEqual(ServerImportFormat.detect(" VMESS://eyJ2IjoiMiJ9"), .vmess)
        XCTAssertEqual(ServerImportFormat.detect("ss://YWVzLTI1Ni1nY206cA@203.0.113.1:8388"), .shadowsocks)
        XCTAssertEqual(ServerImportFormat.detect("hysteria2://x@example.com:443"), .hysteria2)
        XCTAssertEqual(ServerImportFormat.detect("ftp://example.com/file"), .unknown)
        XCTAssertEqual(ServerImportFormat.detect(""), .unknown)
    }

    func testAwgConfPreviewReadsOnlyPeerEndpoint() {
        let conf = """
        [Interface]
        PrivateKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
        Address = 10.8.0.2/32
        Endpoint = 198.51.100.9:1

        [Peer]
        PublicKey = BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=
        AllowedIPs = 0.0.0.0/0
        Endpoint = vpn.example.com:51820
        """
        XCTAssertEqual(AmneziaWGConfPreview.parse(conf), AmneziaWGConfPreview(host: "vpn.example.com", port: 51820))
        XCTAssertTrue(ServerImportFormat.isSubmittable(conf))

        let noPeer = "[Interface]\nAddress = 10.8.0.2/32"
        XCTAssertNil(AmneziaWGConfPreview.parse(noPeer))
        XCTAssertFalse(ServerImportFormat.isSubmittable(noPeer))
        XCTAssertNil(AmneziaWGConfPreview.parse("[Interface]\n[Peer]\nEndpoint = 203.0.113.7:70000"))
    }

    func testSubmittableRules() {
        XCTAssertTrue(ServerImportFormat.isSubmittable("vpn://AAAA"))
        XCTAssertFalse(ServerImportFormat.isSubmittable("vpn://"))
        XCTAssertFalse(ServerImportFormat.isSubmittable("vless://not-a-uuid@example.com:443"))
        XCTAssertFalse(ServerImportFormat.isSubmittable("hello"))
        XCTAssertTrue(ServerImportFormat.isSubmittable("trojan://p@203.0.113.1:443"))
        XCTAssertTrue(ServerImportFormat.isSubmittable("ss://YWVzLTI1Ni1nY206cEAyMDMuMC4xMTMuMTo4Mzg4"))
        XCTAssertFalse(ServerImportFormat.isSubmittable("vmess://"))
        XCTAssertFalse(ServerImportFormat.isSubmittable("trojan://p@203.0.113.1 :443"))
    }

    func testWireGuardIsServedByTheAmneziaEngine() {
        let wg = profile("g", protocol: "wireguard", transport: "udp", security: "awg")
        XCTAssertEqual(wg.engineKind, .amneziaWG)
        XCTAssertEqual(wg.protocolDisplay, "WireGuard · UDP")
        XCTAssertEqual(profile("a", protocol: "amneziawg", transport: "udp", security: "awg").protocolDisplay, "AmneziaWG 3.1 · UDP")
        XCTAssertEqual(profile("t", protocol: "trojan", transport: "ws", security: "tls").protocolDisplay, "Trojan · WS/TLS")
        XCTAssertEqual(profile("s", protocol: "shadowsocks", transport: "tcp", security: "none").protocolDisplay, "Shadowsocks · TCP")
        XCTAssertEqual(profile("v", protocol: "vmess", transport: "grpc", security: "tls").protocolDisplay, "VMess · gRPC/TLS")
    }

    func testPlainWireGuardDetectionReadsOnlyKeyNames() {
        let plain = "[Interface]\nPrivateKey = AAAA\nAddress = 10.9.0.2/32\nJc = 0\n\n[Peer]\nEndpoint = 203.0.113.8:51820"
        XCTAssertTrue(AmneziaWGConfPreview.isPlainWireGuard(plain))
        for line in ["Jc = 4", "H1 = 1234", "I1 = <b 0x01>", "HeaderProtectionKey = AAAA"] {
            let awg = plain.replacingOccurrences(of: "Jc = 0", with: line)
            XCTAssertFalse(AmneziaWGConfPreview.isPlainWireGuard(awg), line)
        }
        // Keys under [Peer] are not interface obfuscation.
        XCTAssertTrue(AmneziaWGConfPreview.isPlainWireGuard(plain + "\nJc = 4"))
    }

    func testReadConfigFileRejectsOversizedAndNonUTF8() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let ok = dir.appendingPathComponent("client.conf")
        try Data("[Interface]\n".utf8).write(to: ok)
        XCTAssertEqual(try ServerConfigInputField.readConfigFile(ok).get(), "[Interface]\n")

        let big = dir.appendingPathComponent("big.conf")
        try Data(count: ServerImportFormat.maxInputBytes + 1).write(to: big)
        guard case .failure = ServerConfigInputField.readConfigFile(big) else {
            return XCTFail("oversized file must be rejected")
        }

        let binary = dir.appendingPathComponent("bin.conf")
        try Data([0xFF, 0xFE, 0xFD]).write(to: binary)
        guard case .failure = ServerConfigInputField.readConfigFile(binary) else {
            return XCTFail("non-UTF-8 file must be rejected")
        }
    }

    func testTrafficRouteDetailNamesEngine() {
        let meta = ClashMetadata(network: "tcp", destinationIP: "203.0.113.5", destinationPort: "443", host: "example.com", processPath: "")
        let proxied = ClashConnection(id: "1", metadata: meta, upload: 1, download: 2, start: "2026-12-12T00:00:00Z", chains: ["xray-upstream"])
        XCTAssertEqual(proxied.routeDetail(engine: .amneziaWG), "Через VPN-туннель (AmneziaWG)")
        XCTAssertEqual(proxied.routeDetail(engine: .xray), "Через VPN-туннель (Xray)")
        let direct = ClashConnection(id: "2", metadata: meta, upload: 1, download: 2, start: "2026-12-12T00:00:00Z", chains: ["direct"])
        XCTAssertEqual(direct.routeDetail(engine: .amneziaWG), "Прямой выход (Direct / LAN)")
    }

    func testDiagnosticsLogsDecodeWithAndWithoutAwg() throws {
        let old = #"{"singbox": "", "xray": "", "pf": ""}"#
        XCTAssertNil(try JSONDecoder().decode(DiagnosticsLogsContent.self, from: Data(old.utf8)).awg)
        let new = #"{"singbox": "", "xray": "", "pf": "", "awg": "handshake ok"}"#
        XCTAssertEqual(try JSONDecoder().decode(DiagnosticsLogsContent.self, from: Data(new.utf8)).awg, "handshake ok")
    }
}
