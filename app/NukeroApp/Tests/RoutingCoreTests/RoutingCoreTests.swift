import CoreRuntime
import Foundation
import RoutingCore
import StateCore
import NukeroSchema
import XCTest

private final class MockRoutingCommandRunner: CommandRunner, @unchecked Sendable {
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

final class RoutingCoreTests: XCTestCase {
    private var tmpDir: URL!
    private var paths: NukeroPaths!

    override func setUpWithError() throws {
        tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nukero-routing-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        paths = NukeroPaths.under(root: tmpDir.path)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpDir)
    }

    func testBuildSingBoxConfigFailClosedAndClashAPIStructure() throws {
        let cfg = try SingBoxBuilder.buildConfig(
            rules: DomainRules.defaultRulesJSON(),
            relayIPs: ["203.0.113.10"],
            paths: paths
        )

        XCTAssertEqual(cfg["log"]?["level"]?.stringValue, "warn")
        XCTAssertEqual(cfg["route"]?["final"]?.stringValue, "xray-upstream")
        XCTAssertEqual(cfg["route"]?["find_process"]?.boolValue, true)
        XCTAssertEqual(cfg["experimental"]?["clash_api"]?["external_controller"]?.stringValue, "127.0.0.1:9090")
        let secret = cfg["experimental"]?["clash_api"]?["secret"]?.stringValue ?? ""
        XCTAssertEqual(secret.count, 32)

        let excludes = cfg["inbounds"]?.arrayValue?.first?["route_exclude_address"]?.arrayValue?.compactMap(\.stringValue) ?? []
        XCTAssertTrue(excludes.contains("203.0.113.10/32"))
        XCTAssertTrue(excludes.contains("224.0.0.0/4"))
        XCTAssertTrue(excludes.contains("255.255.255.255/32"))

        // Verify encrypted DoH 77.88.8.8:443 for dns-direct
        let dnsServers = cfg["dns"]?["servers"]?.arrayValue ?? []
        let dnsDirect = dnsServers.first { $0["tag"]?.stringValue == "dns-direct" }
        XCTAssertEqual(dnsDirect?["type"]?.stringValue, "https")
        XCTAssertEqual(dnsDirect?["server"]?.stringValue, "77.88.8.8")
        XCTAssertEqual(dnsDirect?["server_port"]?.intValue, 443)
        XCTAssertEqual(dnsDirect?["tls"]?["server_name"]?.stringValue, "common.dot.dns.yandex.net")
        XCTAssertNil(dnsDirect?["detour"])
    }

    func testDomainSpecificityPrecedenceAndAppRegexAndProcessPath() throws {
        let rules: JSONValue = .object([
            "apps": .array([
                .object(["id": .string("a1"), "name": .string("MyApp"), "bundlePath": .string("/Applications/My App.app"), "action": .string("proxy"), "enabled": .bool(true)]),
                .object(["id": .string("a2"), "name": .string("curl"), "bundlePath": .string("/usr/bin/curl"), "action": .string("direct"), "enabled": .bool(true)]),
                .object(["id": .string("a3"), "name": .string("Bad"), "bundlePath": .string("/Applications/Bad.app"), "action": .string("block"), "enabled": .bool(true)]),
            ]),
            "domains": .array([
                .object(["id": .string("d1"), "domain": .string("special.ru"), "action": .string("proxy"), "enabled": .bool(true)]),
                .object(["id": .string("d2"), "domain": .string("example.com"), "action": .string("proxy"), "enabled": .bool(true)]),
                .object(["id": .string("d3"), "domain": .string("local.example.com"), "action": .string("direct"), "enabled": .bool(true)]),
                .object(["id": .string("d4"), "domain": .string("sub.a.example.com"), "action": .string("proxy"), "enabled": .bool(true)]),
                .object(["id": .string("d5"), "domain": .string("a.example.com"), "action": .string("direct"), "enabled": .bool(true)]),
                .object(["id": .string("d6"), "domain": .string("ads.example.com"), "action": .string("block"), "enabled": .bool(true)]),
            ]),
            "presets": .object([
                "aiServicesProxy": .bool(true),
                "ruDirect": .bool(true),
                "blockQuic": .bool(true),
                "udpProxy": .bool(false),
            ]),
        ])

        let cfg = try SingBoxBuilder.buildConfig(rules: rules, relayIPs: ["203.0.113.10"], apiSecret: "0123456789abcdef0123456789abcdef", paths: paths)

        // Verify specificity order: sub.a.example.com (4 labels) precedes a.example.com (3 labels) precedes example.com (2 labels)
        let routeRules = cfg["route"]?["rules"]?.arrayValue ?? []
        let domainOrder = routeRules.flatMap { $0["domain_suffix"]?.arrayValue?.compactMap(\.stringValue) ?? [] }
        let idxSub = domainOrder.firstIndex(of: "sub.a.example.com")
        let idxA = domainOrder.firstIndex(of: "a.example.com")
        let idxLocal = domainOrder.firstIndex(of: "local.example.com")
        let idxExample = domainOrder.firstIndex(of: "example.com")
        let idxSpecialRu = domainOrder.firstIndex(of: "special.ru")
        let idxRu = domainOrder.firstIndex(of: ".ru")
        XCTAssertNotNil(idxSub); XCTAssertNotNil(idxA); XCTAssertNotNil(idxLocal)
        XCTAssertNotNil(idxExample); XCTAssertNotNil(idxSpecialRu); XCTAssertNotNil(idxRu)
        if let s = idxSub, let a = idxA, let l = idxLocal, let e = idxExample, let sr = idxSpecialRu, let r = idxRu {
            XCTAssertLessThan(s, a)
            XCTAssertLessThan(a, e)
            XCTAssertLessThan(l, e)
            XCTAssertLessThan(sr, r)
        }

        // Verify app regex escapes space and dot matching Python re.escape()
        let appRegexRule = routeRules.first { $0["process_path_regex"] != nil }
        XCTAssertEqual(appRegexRule?["process_path_regex"]?.arrayValue?.first?.stringValue, #"^/Applications/My\ App\.app/.*"#)
        XCTAssertEqual(appRegexRule?["outbound"]?.stringValue, "xray-upstream")

        // Verify CLI binary uses exact process_path
        let cliRule = routeRules.first { $0["process_path"] != nil }
        XCTAssertEqual(cliRule?["process_path"]?.arrayValue?.first?.stringValue, "/usr/bin/curl")
        XCTAssertEqual(cliRule?["outbound"]?.stringValue, "direct")

        // Verify block app uses action: reject
        let blockApp = routeRules.first { $0["process_path_regex"]?.arrayValue?.first?.stringValue?.contains("Bad") == true }
        XCTAssertEqual(blockApp?["action"]?.stringValue, "reject")

        // Verify udpProxy: false emits trailing network: udp reject
        let lastRule = routeRules.last
        XCTAssertEqual(lastRule?["network"]?.stringValue, "udp")
        XCTAssertEqual(lastRule?["action"]?.stringValue, "reject")
    }

    func testExplainRoutingTargetForDomainURLAppAndFallback() {
        let resRu = DomainRules.explain(target: "https://yastatic.net/s3/home/app.js", rules: DomainRules.defaultRulesJSON())
        XCTAssertEqual(resRu["targetType"]?.stringValue, "domain")
        XCTAssertEqual(resRu["normalizedTarget"]?.stringValue, "yastatic.net")
        XCTAssertEqual(resRu["resolvedAction"]?.stringValue, "direct")
        XCTAssertEqual(resRu["resolvedOutbound"]?.stringValue, "direct")
        XCTAssertEqual(resRu["resolvedDns"]?.stringValue, "dns-direct")

        let resFallback = DomainRules.explain(target: "unknown-site.org", rules: DomainRules.defaultRulesJSON())
        XCTAssertEqual(resFallback["fallback"]?.boolValue, true)
        XCTAssertEqual(resFallback["winningRule"], .null)
        XCTAssertEqual(resFallback["resolvedOutbound"]?.stringValue, "xray-upstream")

        let appRules: JSONValue = .object([
            "apps": .array([
                .object(["id": .string("1"), "name": .string("Telegram"), "bundlePath": .string("/Applications/Telegram.app"), "action": .string("proxy"), "enabled": .bool(true)]),
            ]),
            "domains": .array([]),
            "presets": .object(["aiServicesProxy": .bool(true), "ruDirect": .bool(true)]),
        ])
        let resApp = DomainRules.explain(target: "/Applications/Telegram.app/Contents/MacOS/Telegram", rules: appRules)
        XCTAssertEqual(resApp["targetType"]?.stringValue, "app")
        XCTAssertEqual(resApp["fallback"]?.boolValue, false)
        XCTAssertEqual(resApp["winningRule"]?["matchType"]?.stringValue, "process_path_regex")
    }

    func testLiveSingBoxCheckValidation() throws {
        // Locate pinned or installed sing-box binary
        let repoRoot = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent()
            .deletingLastPathComponent()
        // NUKERO_SINGBOX_BIN: the freshly built pinned binary (scripts/fetch-third-party.sh cache) takes precedence.
        let candidates = (ProcessInfo.processInfo.environment["NUKERO_SINGBOX_BIN"].map { [$0] } ?? []) + [
            "/usr/local/libexec/nukero-singbox",
            repoRoot.appendingPathComponent("third_party/sing-box").path,
            "/opt/homebrew/bin/sing-box",
            "/usr/local/bin/sing-box",
        ]
        guard let bin = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            throw XCTSkip("sing-box binary not found in environment")
        }

        let cfg = try SingBoxBuilder.buildConfig(rules: DomainRules.defaultRulesJSON(), relayIPs: ["203.0.113.10"], paths: paths)
        let data = try cfg.encodeData(pretty: true, sortedKeys: false)
        let cfgPath = tmpDir.appendingPathComponent("sing-box-check.json").path
        try data.write(to: URL(fileURLWithPath: cfgPath))

        let out = BoundedProcess().run(bin, ["check", "-c", cfgPath], timeout: 10)
        XCTAssertTrue(out.succeeded, "sing-box check failed: \(out.stderr)\n\(out.stdout)")
    }

    func testApplyRulesRollbackWhenSingBoxHealthCheckFails() throws {
        let initialRules = DomainRules.defaultRulesJSON()
        try AtomicFile.write(try initialRules.encodeData(pretty: true, sortedKeys: false), to: paths.rulesFilePath, mode: 0o644)
        try AtomicFile.writeText("{\"old\":true}\n", to: paths.singboxConfPath, mode: 0o600)

        let runner = MockRoutingCommandRunner { path, args in
            if args.first == "check" {
                return CommandOutput(status: 0, stdout: "")
            }
            if path.hasSuffix("launchctl") && args == ["print", "system/com.nukero.singbox"] {
                return CommandOutput(status: 0, stdout: "state = running\npid = 1234\n")
            }
            if path.hasSuffix("ifconfig") && args == ["utun99"] {
                return CommandOutput(status: 1, stdout: "", stderr: "does not exist")
            }
            return CommandOutput(status: 0, stdout: "")
        }

        let updatedRules: JSONValue = .object([
            "apps": .array([]),
            "domains": .array([.object(["id": .string("1"), "domain": .string("example.com"), "action": .string("block"), "enabled": .bool(true)])]),
            "presets": .object(["aiServicesProxy": .bool(true), "ruDirect": .bool(true)]),
        ])

        XCTAssertThrowsError(try SingBoxBuilder.applyRulesLocked(
            updatedRules,
            paths: paths,
            runner: runner,
            pollIntervalSec: 0
        ))

        // Rolled back to previous sing-box.json
        let restoredSB = try String(contentsOfFile: paths.singboxConfPath, encoding: .utf8)
        XCTAssertEqual(restoredSB, "{\"old\":true}\n")
    }

    func testRenderConfigsWritesSingBoxEgressAndMeta() throws {
        let serversDoc = """
        {
          "activeId": "srv-1",
          "servers": [
            {"id": "srv-1", "name": "Test", "protocol": "vless", "host": "203.0.113.42", "port": 443, "resolvedIps": ["203.0.113.42"]}
          ]
        }
        """
        try AtomicFile.writeText(serversDoc, to: paths.serversFilePath, mode: 0o600)
        try SingBoxBuilder.renderConfigs(paths: paths, runner: MockRoutingCommandRunner { _, _ in CommandOutput(status: 0, stdout: "") })

        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.singboxConfPath))
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.pfEgressFile))
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.activeServerMetaPath))

        let egress = try String(contentsOfFile: paths.pfEgressFile, encoding: .utf8)
        XCTAssertTrue(egress.contains("203.0.113.42"))
    }

    /// ADR 0006 contract: custom sing-box is built with only `with_gvisor,with_clash_api` (+ Go linkname tags).
    /// Ensure SingBoxBuilder never emits inbound, outbound, DNS, or experimental types requiring excluded tags
    /// (wireguard, tailscale, naive, quic/h3 DNS, utls, acme, dhcp, openvpn, openconnect).
    func testSingBoxConfigUsesOnlyMinimalCustomBuildTags() throws {
        let cfg = try SingBoxBuilder.buildConfig(
            rules: DomainRules.defaultRulesJSON(),
            relayIPs: ["203.0.113.10"],
            paths: paths
        )

        let allowedInboundTypes: Set<String> = ["tun"]
        let allowedOutboundTypes: Set<String> = ["socks", "direct"]
        let allowedDNSTypes: Set<String> = ["https", "tls", "local", "udp", "tcp"]
        let allowedExperimentalKeys: Set<String> = ["clash_api"]

        for inbound in cfg["inbounds"]?.arrayValue ?? [] {
            let type = inbound["type"]?.stringValue ?? ""
            XCTAssertTrue(allowedInboundTypes.contains(type), "Unexpected inbound type '\(type)' for minimal sing-box build")
            if type == "tun" {
                XCTAssertEqual(inbound["stack"]?.stringValue, "gvisor")
            }
            XCTAssertNil(inbound["tls"]?["acme"], "ACME requires with_acme tag")
        }

        for outbound in cfg["outbounds"]?.arrayValue ?? [] {
            let type = outbound["type"]?.stringValue ?? ""
            XCTAssertTrue(allowedOutboundTypes.contains(type), "Unexpected outbound type '\(type)' for minimal sing-box build")
            XCTAssertNil(outbound["tls"]?["utls"], "uTLS requires with_utls tag")
        }

        for dnsServer in cfg["dns"]?["servers"]?.arrayValue ?? [] {
            let type = dnsServer["type"]?.stringValue ?? ""
            XCTAssertTrue(allowedDNSTypes.contains(type), "Unexpected DNS type '\(type)' for minimal sing-box build")
            XCTAssertNil(dnsServer["tls"]?["utls"], "DNS uTLS requires with_utls tag")
        }

        let experimentalKeys = Set((cfg["experimental"]?.objectValue ?? [:]).keys)
        XCTAssertTrue(experimentalKeys.isSubset(of: allowedExperimentalKeys), "Unexpected experimental keys: \(experimentalKeys)")
    }
}
