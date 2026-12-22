import BypassProbeCore
import CoreRuntime
import Foundation
import RoutingCore
import ServerCore
import StateCore
import SysNetCore
import NukeroSchema
import XCTest

private struct StaticProber: BypassProbing, Sendable {
    var hostMap: [String: [String]] = [:]
    var pingResults: [ProbeServerResult] = []
    var onPing: (@Sendable ([[String: JSONValue]]) -> [ProbeServerResult])?

    func resolveHostIPv4(_ host: String) -> [String] {
        if let mapped = hostMap[host] { return mapped }
        if BypassProbeClient.isIPv4Literal(host) { return [host] }
        return ["203.0.113.10"]
    }

    func physicalDefaultInterface() -> String? { "en0" }

    func resolveIPv4DirectViaGID890(hostname: String, dnsServers: [String], timeout: TimeInterval) -> [String] {
        resolveHostIPv4(hostname)
    }

    func pingServersViaGID890(servers: [[String: JSONValue]], timeout: TimeInterval, settings: PingSettings?) -> [ProbeServerResult] {
        if let onPing { return onPing(servers) }
        return pingResults
    }
}

private final class MockServerCommandRunner: CommandRunner, @unchecked Sendable {
    var calls: [[String]] = []
    var handler: (String, [String]) -> CommandOutput

    init(handler: @escaping (String, [String]) -> CommandOutput) {
        self.handler = handler
    }

    func run(_ path: String, _ args: [String], timeout: TimeInterval) -> CommandOutput {
        calls.append([path] + args)
        return handler(path, args)
    }
}

final class ServerCoreTests: XCTestCase {
    private var tmpDir: URL!
    private var paths: NukeroPaths!

    private let testKeyA = Data(repeating: 0x11, count: 32).base64EncodedString()
    private let testKeyB = Data(repeating: 0x22, count: 32).base64EncodedString()
    private let testKeyC = Data(repeating: 0x33, count: 32).base64EncodedString()
    private let testUUID = "11111111-2222-3333-4444-555555555555"

    override func setUpWithError() throws {
        tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nukero-server-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        paths = NukeroPaths.under(root: tmpDir.path)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpDir)
    }

    private func findInstalledOrCachedBinary(installed: String, cacheName: String) -> String? {
        let fm = FileManager.default
        if fm.isExecutableFile(atPath: installed) {
            return installed
        }
        let cacheRoot = (NSHomeDirectory() as NSString).appendingPathComponent("Library/Caches/Nukero/third_party")
        if let entries = try? fm.contentsOfDirectory(atPath: cacheRoot) {
            for entry in entries.sorted().reversed() {
                let cand = ((cacheRoot as NSString).appendingPathComponent(entry) as NSString).appendingPathComponent(cacheName)
                if fm.isExecutableFile(atPath: cand) {
                    return cand
                }
            }
        }
        return nil
    }

    // MARK: - VLESS URI

    func testParseVlessRealityAndXHTTP() throws {
        let prober = StaticProber(hostMap: ["relay.example.com": ["203.0.113.11"]])
        let uri = "vless://\(testUUID)@relay.example.com:443?encryption=none&flow=xtls-rprx-vision&security=reality&sni=example.org&fp=chrome&pbk=TEST_PBK_VALUE&sid=abcd&spx=%2F&type=tcp#DE%20Frankfurt"
        let profile = try VlessURIParser.parse(uri, prober: prober)

        XCTAssertEqual(profile["name"]?.stringValue, "DE Frankfurt")
        XCTAssertEqual(profile["protocol"]?.stringValue, "vless")
        XCTAssertEqual(profile["host"]?.stringValue, "relay.example.com")
        XCTAssertEqual(profile["port"]?.intValue, 443)
        XCTAssertEqual(profile["security"]?.stringValue, "reality")
        XCTAssertEqual(profile["transport"]?.stringValue, "tcp")
        XCTAssertEqual(profile["sni"]?.stringValue, "example.org")
        XCTAssertEqual(profile["flow"]?.stringValue, "xtls-rprx-vision")
        XCTAssertNil(profile["allowInsecure"], "Xray 26 removed allowInsecure; the profile records TLS flags instead")
        XCTAssertEqual(profile["tlsInsecureIgnored"]?.boolValue, false)

        // Check inbounds are strictly loopback with UDP enabled on SOCKS
        let inbounds = profile["xrayConfig"]?["inbounds"]?.arrayValue ?? []
        let socks = inbounds.first { $0["tag"]?.stringValue == "socks-in" }
        XCTAssertEqual(socks?["listen"]?.stringValue, "127.0.0.1")
        XCTAssertEqual(socks?["port"]?.intValue, 18088)
        XCTAssertEqual(socks?["settings"]?["udp"]?.boolValue, true)
        XCTAssertEqual(socks?["settings"]?["ip"]?.stringValue, "127.0.0.1")

        // Check outbounds have NO freedom/direct
        let outbounds = profile["xrayConfig"]?["outbounds"]?.arrayValue ?? []
        XCTAssertFalse(outbounds.contains { ["freedom", "direct"].contains($0["protocol"]?.stringValue ?? "") })

        // XHTTP + TLS auto ALPN + extra JSON
        let xhttpURI = "vless://\(testUUID)@203.0.113.12:8443?type=xhttp&security=tls&sni=cdn.example.com&path=%2Fapi&mode=packet-up&extra=%7B%22xmux%22%3A%7B%22maxConnections%22%3A1%7D%7D#XHTTP"
        let xhttpProfile = try VlessURIParser.parse(xhttpURI, prober: prober)
        let stream = xhttpProfile["xrayConfig"]?["outbounds"]?.arrayValue?.first?["streamSettings"]
        XCTAssertEqual(stream?["network"]?.stringValue, "xhttp")
        XCTAssertEqual(stream?["tlsSettings"]?["alpn"]?.arrayValue?.compactMap(\.stringValue), ["h2", "h3"])
        XCTAssertEqual(stream?["xhttpSettings"]?["extra"]?["xmux"]?["maxConnections"]?.intValue, 1)

        // Invalid cases
        XCTAssertThrowsError(try VlessURIParser.parse("vless://not-a-uuid@203.0.113.1:443?security=tls", prober: prober))
        XCTAssertThrowsError(try VlessURIParser.parse("vless://\(testUUID)@203.0.113.1:443?security=reality", prober: prober))
        XCTAssertThrowsError(try VlessURIParser.parse("vless://\(testUUID)@203.0.113.1:99999?security=tls", prober: prober))
    }

    // MARK: - Trojan, Shadowsocks, VMess

    func testParseTrojanShadowsocksAndVMess() throws {
        let prober = StaticProber()

        // Trojan
        let trojan = try TrojanURIParser.parse("trojan://secret%21pass@203.0.113.20:443?type=ws&path=%2Fws&sni=t.example.com#Trojan+1", prober: prober)
        XCTAssertEqual(trojan["protocol"]?.stringValue, "trojan")
        XCTAssertEqual(trojan["security"]?.stringValue, "tls")
        XCTAssertEqual(trojan["transport"]?.stringValue, "ws")
        XCTAssertThrowsError(try TrojanURIParser.parse("trojan://pass@203.0.113.20:443?security=none", prober: prober))

        // Shadowsocks SIP002 base64url + legacy base64 + SS-2022
        let credsB64 = Data("chacha20-ietf-poly1305:my-secret-pw".utf8).base64EncodedString()
            .replacingOccurrences(of: "+", with: "-")
            .replacingOccurrences(of: "/", with: "_")
            .replacingOccurrences(of: "=", with: "")
        let ss = try ShadowsocksURIParser.parse("ss://\(credsB64)@203.0.113.21:8388#SS%20Node", prober: prober)
        XCTAssertEqual(ss["protocol"]?.stringValue, "shadowsocks")
        let ssMethod = ss["xrayConfig"]?["outbounds"]?.arrayValue?.first?["settings"]?["servers"]?.arrayValue?.first?["method"]?.stringValue
        XCTAssertEqual(ssMethod, "chacha20-poly1305")
        XCTAssertThrowsError(try ShadowsocksURIParser.parse("ss://\(credsB64)@203.0.113.21:8388?plugin=obfs-local#Bad", prober: prober))
        XCTAssertThrowsError(try ShadowsocksURIParser.parse("ss://rc4-md5:pw@203.0.113.21:8388", prober: prober))

        // VMess v2rayN JSON
        let vmessJSON = """
        {"v":"2","ps":"VMess Node","add":"203.0.113.22","port":"443","id":"\(testUUID)","aid":"0","scy":"auto","net":"ws","type":"none","host":"vm.example.com","path":"/vm","tls":"tls","sni":"vm.example.com"}
        """
        let vmessB64 = Data(vmessJSON.utf8).base64EncodedString()
        let vmess = try VmessURIParser.parse("vmess://\(vmessB64)", prober: prober)
        XCTAssertEqual(vmess["protocol"]?.stringValue, "vmess")
        XCTAssertEqual(vmess["name"]?.stringValue, "VMess Node")
        XCTAssertEqual(vmess["transport"]?.stringValue, "ws")
        XCTAssertEqual(vmess["security"]?.stringValue, "tls")

        // VMess alterId > 0 rejected
        let badAidJSON = """
        {"v":"2","ps":"Bad","add":"203.0.113.22","port":"443","id":"\(testUUID)","aid":"64","net":"tcp","tls":"tls"}
        """
        XCTAssertThrowsError(try VmessURIParser.parse("vmess://\(Data(badAidJSON.utf8).base64EncodedString())", prober: prober))
    }

    // MARK: - AmneziaWG & WireGuard .conf

    func testParseAWGAndPlainWireGuardConf() throws {
        let awgText = """
        [Interface]
        PrivateKey = \(testKeyA)
        Address = 10.8.1.2/32, fd00::2/128
        DNS = 1.1.1.1, 2606:4700:4700::1111, search.local
        MTU = 1380
        PostUp = echo SHOULD_NEVER_RUN
        Table = off
        Jc = 4
        Jmin = 40
        Jmax = 70
        S1 = 15
        S2 = 25
        H1 = 1000-2000
        I1 = <b 0x010203>

        [Peer]
        PublicKey = \(testKeyB)
        PresharedKey = \(testKeyC)
        Endpoint = 203.0.113.30:51820
        AllowedIPs = 0.0.0.0/0, ::/0
        PersistentKeepalive = 25
        """

        XCTAssertTrue(AWGConfig.looksLikeAWGConf(awgText))
        let cfg = try AWGConfig.parseConf(awgText)
        XCTAssertFalse(AWGConfig.isPlainWireGuard(cfg))
        XCTAssertEqual(cfg["interface"]?["addresses"]?.arrayValue?.compactMap(\.stringValue), ["10.8.1.2/32"])
        XCTAssertEqual(cfg["interface"]?["dns"]?.arrayValue?.compactMap(\.stringValue), ["1.1.1.1"])
        XCTAssertEqual(cfg["interface"]?["mtu"]?.intValue, 1380)
        XCTAssertEqual(cfg["peer"]?["allowedIPs"]?.arrayValue?.compactMap(\.stringValue), ["0.0.0.0/0"])
        XCTAssertEqual(cfg["obfuscation"]?["jc"]?.intValue, 4)
        XCTAssertEqual(cfg["obfuscation"]?["h1"]?.stringValue, "1000-2000")

        let daemon = try AWGConfig.buildDaemonConfig(awgConfig: cfg, endpointIP: "203.0.113.30", paths: paths)
        XCTAssertEqual(daemon["listen"]?["socks"]?.stringValue, "127.0.0.1:18088")
        XCTAssertEqual(daemon["listen"]?["http"]?.stringValue, "127.0.0.1:18089")
        XCTAssertEqual(AWGConfig.daemonConfigEndpointIP(daemon), "203.0.113.30")

        // Plain WireGuard detection
        let wgText = """
        [Interface]
        PrivateKey = \(testKeyA)
        Address = 10.9.0.2/24
        [Peer]
        PublicKey = \(testKeyB)
        Endpoint = 203.0.113.31:51820
        AllowedIPs = 0.0.0.0/0
        """
        let wgCfg = try AWGConfig.parseConf(wgText)
        XCTAssertTrue(AWGConfig.isPlainWireGuard(wgCfg))
        let fields = try AWGConfig.profileFields(for: wgCfg)
        XCTAssertEqual(fields["protocol"]?.stringValue, "wireguard")

        // Partial AllowedIPs rejected
        let partial = wgText.replacingOccurrences(of: "0.0.0.0/0", with: "10.0.0.0/8")
        XCTAssertThrowsError(try AWGConfig.parseConf(partial))

        // Error never quotes secret PrivateKey value
        let badKey = wgText.replacingOccurrences(of: testKeyA, with: "SUPER_SECRET_INVALID_KEY")
        do {
            _ = try AWGConfig.parseConf(badKey)
            XCTFail("Expected invalid PrivateKey error")
        } catch {
            XCTAssertFalse("\(error)".contains("SUPER_SECRET_INVALID_KEY"))
            XCTAssertTrue("\(error)".contains("PrivateKey"))
        }

        // Live `nukero-awg check` if installed
        if let awgBin = findInstalledOrCachedBinary(installed: "/usr/local/libexec/nukero-awg", cacheName: "nukero-awg") {
            let livePaths = NukeroPaths(
                runDir: paths.runDir,
                etcDir: paths.etcDir,
                dbDir: paths.dbDir,
                logDir: tmpDir.path,
                libexecDir: (awgBin as NSString).deletingLastPathComponent
            )
            let (ok, msg) = AWGConfig.validateDaemonConfig(daemon, paths: livePaths)
            XCTAssertTrue(ok, "Live nukero-awg check failed: \(msg)")
        }
    }

    // MARK: - Amnezia vpn:// key (CZlib)

    func testAmneziaKeyEncodeDecodeAndSelection() throws {
        let awgConf = """
        [Interface]
        PrivateKey = \(testKeyA)
        Address = 10.8.1.2/32
        DNS = $PRIMARY_DNS, $SECONDARY_DNS
        Jc = 3
        Jmin = 10
        Jmax = 20
        [Peer]
        PublicKey = \(testKeyB)
        Endpoint = 203.0.113.40:51820
        AllowedIPs = 0.0.0.0/0
        """
        let lastConfigJSON = try String(
            decoding: JSONValue.object(["config": .string(awgConf)]).encodeData(pretty: false, sortedKeys: true),
            as: UTF8.self
        )
        let doc: [String: JSONValue] = [
            "description": .string("My Amnezia Server"),
            "dns1": .string("1.1.1.1"),
            "dns2": .string("8.8.8.8"),
            "defaultContainer": .string("amnezia-xray"),
            "containers": .array([
                .object(["container": .string("amnezia-xray"), "xray": .object(["last_config": .string("{}")])]),
                .object(["container": .string("amnezia-awg"), "awg": .object(["last_config": .string(lastConfigJSON)])]),
            ]),
        ]

        let key = try AmneziaKeyDecoder.encodeKey(doc, compress: true)
        XCTAssertTrue(key.hasPrefix("vpn://"))
        let extracted = try AmneziaKeyDecoder.extractConfig(key)
        XCTAssertEqual(extracted.kind, "awg")
        XCTAssertEqual(extracted.container, "amnezia-awg")
        XCTAssertEqual(extracted.name, "My Amnezia Server")
        XCTAssertEqual(extracted.skipped, ["amnezia-xray"])
        XCTAssertEqual(extracted.dnsSubstitutions["$PRIMARY_DNS"], "1.1.1.1")
        XCTAssertEqual(extracted.dnsSubstitutions["$SECONDARY_DNS"], "8.8.8.8")

        // Uncompressed key also works
        let plainKey = try AmneziaKeyDecoder.encodeKey(doc, compress: false)
        let extractedPlain = try AmneziaKeyDecoder.extractConfig(plainKey)
        XCTAssertEqual(extractedPlain.kind, "awg")

        // Oversized declared length rejected BEFORE decompression
        var fakeHeader = Data([0x00, 0x20, 0x00, 0x00, 0x78, 0x9C]) // 2 MiB
        let bombKey = "vpn://" + fakeHeader.base64EncodedString().replacingOccurrences(of: "=", with: "")
        XCTAssertThrowsError(try AmneziaKeyDecoder.decodeDocument(bombKey))
        fakeHeader.removeAll()
    }

    // MARK: - Xray normalization & 2-hop chaining

    func testXrayNormalizationAndChainedRelay() throws {
        let prober = StaticProber(hostMap: [
            "exit.example.com": ["203.0.113.50"],
            "entry.example.com": ["203.0.113.51"],
        ])
        let exitProfile = try VlessURIParser.parse(
            "vless://\(testUUID)@exit.example.com:443?type=xhttp&security=tls&sni=exit.example.com&extra=%7B%22xmux%22%3A%7B%22maxConnections%22%3A1%7D%7D#Exit",
            prober: prober
        )
        let entryProfile = try VlessURIParser.parse(
            "vless://\(testUUID)@entry.example.com:443?type=tcp&security=tls&sni=entry.example.com#Entry",
            prober: prober
        )

        var exitCfg = exitProfile["xrayConfig"]!.objectValue!
        let entryCfg = entryProfile["xrayConfig"]!.objectValue!

        // XHTTP xmux floor raised from 1 to 6
        let changed = XrayConfigBuilder.normalizeDaemonConfig(&exitCfg)
        XCTAssertTrue(changed)
        let raised = exitCfg["outbounds"]?.arrayValue?.first?["streamSettings"]?["xhttpSettings"]?["extra"]?["xmux"]?["maxConnections"]?.intValue
        XCTAssertEqual(raised, 6)

        // 2-hop chained config
        let chained = try XrayConfigBuilder.buildChainedConfig(exitConfig: exitCfg, relayConfig: entryCfg)
        let outbounds = chained["outbounds"]?.arrayValue ?? []
        XCTAssertEqual(outbounds.count, 2)
        XCTAssertEqual(outbounds[0]["streamSettings"]?["sockopt"]?["dialerProxy"]?.stringValue, "relay-entry")
        XCTAssertEqual(outbounds[1]["tag"]?.stringValue, "relay-entry")

        // Live `nukero-xray run -test` if available
        if let xrayBin = findInstalledOrCachedBinary(installed: "/usr/local/libexec/nukero-xray", cacheName: "xray") {
            let livePaths = NukeroPaths(
                runDir: paths.runDir,
                etcDir: paths.etcDir,
                dbDir: paths.dbDir,
                logDir: tmpDir.path,
                libexecDir: (xrayBin as NSString).deletingLastPathComponent
            )
            let (ok, msg) = XrayConfigBuilder.validateConfig(chained, paths: livePaths)
            XCTAssertTrue(ok, "Live nukero-xray run -test failed on chained config: \(msg)")
        }
    }

    // MARK: - Server names, Store, Commands, Ping

    func testRulesApplySerializesWithActivation() throws {
        let root = try XCTUnwrap(paths)
        try DesiredState.write(.off, paths: root)
        let prober = StaticProber()
        let runner = MockServerCommandRunner { _, _ in CommandOutput(status: 0, stdout: "", stderr: "") }
        let imported = ServerCommands.importServer(
            rawInput: "vless://\(testUUID)@relay.example.com:443?security=tls&sni=relay.example.com#Relay",
            paths: root, runner: runner, prober: prober)
        let id = try XCTUnwrap(imported.payload["server"]?["id"]?.stringValue)
        let validating = DispatchSemaphore(value: 0)
        let resume = DispatchSemaphore(value: 0)
        let rulesDone = DispatchSemaphore(value: 0)
        let activationStarted = DispatchSemaphore(value: 0)
        let activationDone = DispatchSemaphore(value: 0)
        let checking = MockServerCommandRunner { _, args in
            if args.contains("check") {
                validating.signal()
                XCTAssertEqual(resume.wait(timeout: .now() + 5), .success)
            }
            return CommandOutput(status: 0, stdout: "", stderr: "")
        }
        DispatchQueue.global().async {
            defer { rulesDone.signal() }
            do {
                try SingBoxBuilder.applyRules(DomainRules.defaultRulesJSON(), paths: root, runner: checking, prober: prober)
            } catch { XCTFail("rules apply failed: \(error)") }
        }
        XCTAssertEqual(validating.wait(timeout: .now() + 5), .success)
        DispatchQueue.global().async {
            activationStarted.signal()
            let result = ServerCommands.activateServer(rawInput: id, fromStdin: true, paths: root,
                                                       runner: runner, prober: prober, pollIntervalSec: 0)
            XCTAssertEqual(result.exitCode, 0)
            activationDone.signal()
        }
        XCTAssertEqual(activationStarted.wait(timeout: .now() + 5), .success)
        let early = activationDone.wait(timeout: .now() + .milliseconds(100))
        resume.signal()
        XCTAssertEqual(early, .timedOut)
        XCTAssertEqual(rulesDone.wait(timeout: .now() + 5), .success)
        if early == .timedOut { XCTAssertEqual(activationDone.wait(timeout: .now() + 5), .success) }
        XCTAssertEqual(try ServerStore.load(paths: root)["activeId"]?.stringValue, id)
        let data = try Data(contentsOf: URL(fileURLWithPath: root.rulesFilePath))
        XCTAssertEqual(try JSONValue.parse(data: data), DomainRules.defaultRulesJSON())
    }

    func testServerNamesAndCommandsLifecycle() throws {
        XCTAssertEqual(try ServerImport.normalizeServerName("  🇩🇪 DE · Relay  "), "🇩🇪 DE · Relay")
        XCTAssertThrowsError(try ServerImport.normalizeServerName("   "))
        XCTAssertThrowsError(try ServerImport.normalizeServerName(String(repeating: "a", count: 65)))
        XCTAssertThrowsError(try ServerImport.normalizeServerName("line1\nline2"))

        let prober = StaticProber(hostMap: [
            "s1.example.com": ["203.0.113.60"],
            "s2.example.com": ["203.0.113.61"],
        ])
        let runner = MockServerCommandRunner { path, args in
            if args.contains("-test") || args.contains("check") {
                return CommandOutput(status: 0, stdout: "ok", stderr: "")
            }
            if path.hasSuffix("pfctl") {
                return CommandOutput(status: 0, stdout: "", stderr: "")
            }
            return CommandOutput(status: 0, stdout: "", stderr: "")
        }

        // Write desired_state = off so activation runs offline
        try DesiredState.write(.off, paths: paths)

        // Import two servers
        let imp1 = ServerCommands.importServer(
            rawInput: "vless://\(testUUID)@s1.example.com:443?security=tls&sni=s1.example.com#Server%201",
            paths: paths,
            runner: runner,
            prober: prober
        )
        XCTAssertEqual(imp1.exitCode, 0)
        let id1 = imp1.payload["server"]?["id"]?.stringValue ?? ""
        XCTAssertFalse(id1.isEmpty)

        let imp2 = ServerCommands.importServer(
            rawInput: "vless://\(testUUID)@s2.example.com:443?security=tls&sni=s2.example.com#Server%202",
            paths: paths,
            runner: runner,
            prober: prober
        )
        XCTAssertEqual(imp2.exitCode, 0)
        let id2 = imp2.payload["server"]?["id"]?.stringValue ?? ""

        // Activate id1 as user -> preferredId becomes id1
        let act1 = ServerCommands.activateServer(rawInput: id1, fromStdin: true, paths: paths, runner: runner, prober: prober, pollIntervalSec: 0)
        XCTAssertEqual(act1.exitCode, 0)
        XCTAssertEqual(try ServerStore.load(paths: paths)["preferredId"]?.stringValue, id1)

        // Activate id2 as failover -> preferredId MUST stay id1
        let act2 = ServerCommands.activateServer(
            rawInput: "{\"id\":\"\(id2)\",\"origin\":\"failover\"}",
            fromStdin: true,
            paths: paths,
            runner: runner,
            prober: prober,
            pollIntervalSec: 0
        )
        XCTAssertEqual(act2.exitCode, 0)
        let storeAfter = try ServerStore.load(paths: paths)
        XCTAssertEqual(storeAfter["activeId"]?.stringValue, id2)
        XCTAssertEqual(storeAfter["preferredId"]?.stringValue, id1)

        // Attach id1 as entry relay to id2
        let setRelay = ServerCommands.updateServer(
            rawJSON: "{\"id\":\"\(id2)\",\"relayServerId\":\"\(id1)\"}",
            paths: paths,
            runner: runner,
            prober: prober,
            pollIntervalSec: 0
        )
        XCTAssertEqual(setRelay.exitCode, 0)
        XCTAssertEqual(setRelay.payload["relayServerId"]?.stringValue, id1)

        // Cannot delete id1 while referenced as entry relay
        let delRef = ServerCommands.deleteServer(rawId: id1, paths: paths, prober: prober)
        XCTAssertEqual(delRef.exitCode, 1)
        XCTAssertTrue((delRef.payload["message"]?.stringValue ?? "").contains("used as entry relay"))

        // Cannot delete active id2
        let delActive = ServerCommands.deleteServer(rawId: id2, paths: paths, prober: prober)
        XCTAssertEqual(delActive.exitCode, 1)

        // Rename id1
        let renameRes = ServerCommands.updateServer(
            rawJSON: "{\"id\":\"\(id1)\",\"name\":\"Entry Relay RU\"}",
            paths: paths,
            runner: runner,
            prober: prober,
            pollIntervalSec: 0
        )
        XCTAssertEqual(renameRes.exitCode, 0)

        // Clear relay and delete id1
        let clearRelay = ServerCommands.updateServer(
            rawJSON: "{\"id\":\"\(id2)\",\"relayServerId\":null}",
            paths: paths,
            runner: runner,
            prober: prober,
            pollIntervalSec: 0
        )
        XCTAssertEqual(clearRelay.exitCode, 0)
        let delOk = ServerCommands.deleteServer(rawId: id1, paths: paths, prober: prober)
        XCTAssertEqual(delOk.exitCode, 0)
        XCTAssertEqual(try ServerCommands.listServers(paths: paths, prober: prober).count, 1)
    }

    func testPingActiveAWGFromStatusAndTwoHopXrayEntryRelay() throws {
        // Prepare active AWG server with fresh status.json (must NEVER be probed directly)
        let awgConf = try AWGConfig.parseConf("""
        [Interface]
        PrivateKey = \(testKeyA)
        Address = 10.8.0.2/32
        Jc = 2
        Jmin = 10
        Jmax = 20
        [Peer]
        PublicKey = \(testKeyB)
        Endpoint = 203.0.113.70:51820
        AllowedIPs = 0.0.0.0/0
        """)
        var awgSrv = try AWGConfig.profileFields(for: awgConf)
        awgSrv["id"] = .string("awg-active")
        awgSrv["name"] = .string("Active AWG")
        awgSrv["resolvedIps"] = .array([.string("203.0.113.70")])
        awgSrv["awgConfig"] = .object(awgConf)

        // Entry relay + 2-hop exit Xray server
        let proberInit = StaticProber(hostMap: [
            "entry.example.com": ["203.0.113.71"],
            "exit.example.com": ["203.0.113.72"],
        ])
        var entrySrv = try VlessURIParser.parse("vless://\(testUUID)@entry.example.com:443?security=tls&sni=entry.example.com#Entry", prober: proberInit)
        entrySrv["id"] = .string("xray-entry")
        var exitSrv = try VlessURIParser.parse("vless://\(testUUID)@exit.example.com:8443?security=tls&sni=exit.example.com#Exit", prober: proberInit)
        exitSrv["id"] = .string("xray-exit")
        exitSrv["relayServerId"] = .string("xray-entry")

        // Write fresh awg status.json for pid 4242
        let now: TimeInterval = 1_700_000_100
        let statusData = try JSONValue.object([
            "pid": .int(4242),
            "up": .bool(true),
            "lastHandshakeUnix": .int(Int64(now) - 15),
            "handshakeRttMs": .int(37),
        ]).encodeData()
        try AtomicFile.write(statusData, to: paths.awgStatusPath, mode: 0o644)

        let runner = MockServerCommandRunner { path, args in
            if path == "/bin/launchctl", args.contains("system/com.nukero.awg") {
                return CommandOutput(status: 0, stdout: "\tpid = 4242\n\tstate = running\n", stderr: "")
            }
            if path == "/bin/ps" {
                return CommandOutput(status: 0, stdout: "_nukero_proxy nukero-proxy nukero-awg\n", stderr: "")
            }
            return CommandOutput(status: 0, stdout: "", stderr: "")
        }

        final class CapturedProbes: @unchecked Sendable {
            private let lock = NSLock()
            private var map: [String: (String, Int)] = [:]
            func record(id: String, host: String, port: Int) {
                lock.lock(); map[id] = (host, port); lock.unlock()
            }
            func get(_ id: String) -> (String, Int)? {
                lock.lock(); defer { lock.unlock() }; return map[id]
            }
        }
        let captured = CapturedProbes()
        let prober = StaticProber(onPing: { servers in
            for s in servers {
                let id = s["id"]?.stringValue ?? ""
                captured.record(id: id, host: s["host"]?.stringValue ?? "", port: s["port"]?.intValue ?? 0)
            }
            return servers.map { s in
                ProbeServerResult(
                    id: s["id"]?.stringValue ?? "",
                    name: s["name"]?.stringValue ?? "",
                    host: s["host"]?.stringValue ?? "",
                    ip: "203.0.113.71",
                    port: s["port"]?.intValue ?? 443,
                    latencyMs: 22,
                    reachable: true,
                    error: nil
                )
            }
        })

        let results = ServerCommands.pingServers(
            servers: [awgSrv, entrySrv, exitSrv],
            activeId: "awg-active",
            paths: paths,
            runner: runner,
            prober: prober,
            now: now
        )

        XCTAssertEqual(results.count, 3)
        // Active AWG must NOT be probed via GID 890 worker
        XCTAssertNil(captured.get("awg-active"))
        XCTAssertEqual(results[0]["id"]?.stringValue, "awg-active")
        XCTAssertEqual(results[0]["reachable"]?.boolValue, true)
        XCTAssertEqual(results[0]["latencyMs"]?.intValue, 37)
        XCTAssertEqual(results[0]["engine"]?.stringValue, "awg")

        // 2-hop Xray exit must probe the entry relay's host:port
        XCTAssertEqual(captured.get("xray-exit")?.0, "entry.example.com")
        XCTAssertEqual(captured.get("xray-exit")?.1, 443)
        XCTAssertEqual(results[2]["engine"]?.stringValue, "xray")

        let targeted = StaticProber(onPing: { servers in
            XCTAssertEqual(servers.count, 1)
            XCTAssertEqual(servers.first?["id"]?.stringValue, "xray-exit")
            XCTAssertEqual(servers.first?["host"]?.stringValue, "entry.example.com")
            XCTAssertEqual(servers.first?["port"]?.intValue, 443)
            XCTAssertEqual(servers.first?["xrayProbeOutbounds"]?.arrayValue?.count, 2)
            return [ProbeServerResult(id: "xray-exit", name: "Exit", host: "entry.example.com",
                                      ip: "203.0.113.71", port: 443, latencyMs: 22, reachable: true, error: nil)]
        })
        let selected = ServerCommands.pingServers(
            servers: [awgSrv, entrySrv, exitSrv], activeId: "awg-active", targetIDs: ["xray-exit"],
            paths: paths, runner: runner, prober: targeted, now: now
        )
        XCTAssertEqual(selected.count, 1)
        XCTAssertEqual(selected.first?["reachable"]?.boolValue, true)

        let noProbe = StaticProber(onPing: { _ in XCTFail("No direct fallback for a broken chain"); return [] })
        var nested = entrySrv
        nested["relayServerId"] = .string("xray-exit")
        var invalid = entrySrv
        invalid["xrayConfig"] = nil
        for catalog in [[exitSrv], [exitSrv, nested], [exitSrv, invalid]] {
            let result = ServerCommands.pingServers(
                servers: catalog, activeId: "awg-active", targetIDs: ["xray-exit"],
                paths: paths, runner: runner, prober: noProbe, now: now
            )
            XCTAssertEqual(result.first?["reachable"]?.boolValue, false)
        }
    }

    func testSyncAWGDaemonConfigPreservesStableIP() throws {
        let awgConf = try AWGConfig.parseConf("""
        [Interface]
        PrivateKey = \(testKeyA)
        Address = 10.8.0.2/32
        [Peer]
        PublicKey = \(testKeyB)
        Endpoint = wg.example.com:51820
        AllowedIPs = 0.0.0.0/0
        """)
        let server: [String: JSONValue] = ["awgConfig": .object(awgConf)]

        // Create a dummy executable nukero-awg script so validateDaemonConfig runs via runner
        try FileManager.default.createDirectory(atPath: (paths.awgBin as NSString).deletingLastPathComponent, withIntermediateDirectories: true)
        try AtomicFile.writeText("#!/bin/sh\nexit 0\n", to: paths.awgBin, mode: 0o755)

        let runner = MockServerCommandRunner { _, _ in
            CommandOutput(status: 0, stdout: "", stderr: "")
        }

        // First sync writes 203.0.113.80
        let first = ServerActivator.syncAWGDaemonConfig(server: server, relayIPs: ["203.0.113.80", "203.0.113.81"], paths: paths, runner: runner)
        XCTAssertTrue(first.changed)
        XCTAssertEqual(first.error, "")

        // Reordered DNS still containing 203.0.113.80 must NOT trigger rewrite
        let second = ServerActivator.syncAWGDaemonConfig(server: server, relayIPs: ["203.0.113.81", "203.0.113.80"], paths: paths, runner: runner)
        XCTAssertFalse(second.changed)
        XCTAssertEqual(second.error, "")

        // Rotated away from 203.0.113.80 MUST rewrite to 203.0.113.82
        let third = ServerActivator.syncAWGDaemonConfig(server: server, relayIPs: ["203.0.113.82"], paths: paths, runner: runner)
        XCTAssertTrue(third.changed)
        XCTAssertEqual(third.error, "")
    }

    func testPingServersAttachesLocalProxyOrXrayProbeOutbounds() throws {
        let proberInit = StaticProber(hostMap: [
            "active.example.com": ["203.0.113.11"],
            "entry.example.com": ["203.0.113.12"],
            "exit.example.com": ["203.0.113.13"],
        ])
        var active = try VlessURIParser.parse(
            "vless://\(testUUID)@active.example.com:443?security=tls&sni=active.example.com#ActiveXray",
            prober: proberInit
        )
        var entrySrv = try VlessURIParser.parse(
            "vless://\(testUUID)@entry.example.com:443?security=tls&sni=entry.example.com#EntryRelay",
            prober: proberInit
        )
        var exitSrv = try VlessURIParser.parse(
            "vless://\(testUUID)@exit.example.com:8443?security=tls&sni=exit.example.com#ChainedExit",
            prober: proberInit
        )
        active["id"] = .string("xray-active")
        entrySrv["id"] = .string("xray-entry")
        exitSrv["id"] = .string("xray-exit")
        exitSrv["relayServerId"] = .string("xray-entry")

        final class CapturePayload: @unchecked Sendable {
            private let lock = NSLock()
            private var byId: [String: [String: JSONValue]] = [:]
            func record(_ s: [String: JSONValue]) {
                lock.lock(); defer { lock.unlock() }
                if let id = s["id"]?.stringValue { byId[id] = s }
            }
            func get(_ id: String) -> [String: JSONValue]? {
                lock.lock(); defer { lock.unlock() }
                return byId[id]
            }
        }

        // Case 1: com.nukero.xray is running -> active uses local proxy 18089, others carry xrayProbeOutbounds
        let runningRunner = MockServerCommandRunner { exe, args in
            if exe == "/bin/launchctl", args == ["print", "system/com.nukero.xray"] {
                return CommandOutput(status: 0, stdout: "state = running\n", stderr: "")
            }
            return CommandOutput(status: 1, stdout: "", stderr: "")
        }
        let cap1 = CapturePayload()
        let prober1 = StaticProber(onPing: { servers in
            for s in servers { cap1.record(s) }
            return servers.map {
                ProbeServerResult(
                    id: $0["id"]?.stringValue ?? "",
                    name: $0["name"]?.stringValue ?? "",
                    host: $0["host"]?.stringValue ?? "",
                    ip: "203.0.113.1",
                    port: $0["port"]?.intValue ?? 443,
                    latencyMs: 95,
                    reachable: true,
                    error: nil
                )
            }
        })
        _ = ServerCommands.pingServers(
            servers: [active, entrySrv, exitSrv],
            activeId: "xray-active",
            paths: paths,
            runner: runningRunner,
            prober: prober1
        )
        XCTAssertEqual(cap1.get("xray-active")?["useLocalProxyPort"]?.intValue, NukeroConstants.httpProxyPort)
        XCTAssertNil(cap1.get("xray-active")?["xrayProbeOutbounds"])
        XCTAssertNil(cap1.get("xray-entry")?["useLocalProxyPort"])
        XCTAssertEqual(cap1.get("xray-entry")?["xrayProbeOutbounds"]?.arrayValue?.count, 1)
        XCTAssertNil(cap1.get("xray-exit")?["useLocalProxyPort"])
        XCTAssertEqual(cap1.get("xray-exit")?["xrayProbeOutbounds"]?.arrayValue?.count, 2)
        XCTAssertEqual(cap1.get("xray-exit")?["host"]?.stringValue, "entry.example.com")

        // Case 2: com.nukero.xray is stopped -> even active Xray uses xrayProbeOutbounds
        let stoppedRunner = MockServerCommandRunner { _, _ in
            CommandOutput(status: 113, stdout: "", stderr: "Could not find service")
        }
        let cap2 = CapturePayload()
        let prober2 = StaticProber(onPing: { servers in
            for s in servers { cap2.record(s) }
            return []
        })
        _ = ServerCommands.pingServers(
            servers: [active],
            activeId: "xray-active",
            paths: paths,
            runner: stoppedRunner,
            prober: prober2
        )
        XCTAssertNil(cap2.get("xray-active")?["useLocalProxyPort"])
        XCTAssertEqual(cap2.get("xray-active")?["xrayProbeOutbounds"]?.arrayValue?.count, 1)
    }
}
