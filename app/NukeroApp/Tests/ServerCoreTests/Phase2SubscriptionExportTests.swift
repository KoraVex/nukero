import BypassProbeCore
import CoreRuntime
import Foundation
import ServerCore
import NukeroSchema
import XCTest

private final class MockPhase2Prober: BypassProbing, @unchecked Sendable {
    var fetchResult: Result<SubscriptionFetchResult, Error>
    var lastHeaders: [(String, String)] = []

    init(fetchResult: Result<SubscriptionFetchResult, Error>) {
        self.fetchResult = fetchResult
    }

    func resolveHostIPv4(_ host: String) -> [String] { ["203.0.113.10"] }
    func physicalDefaultInterface() -> String? { "en0" }

    func fetchSubscriptionViaUnprivilegedWorker(
        url: String,
        userAgent: SubscriptionUserAgent,
        extraHeaders: [(String, String)],
        timeout: TimeInterval
    ) -> Result<SubscriptionFetchResult, Error> {
        lastHeaders = extraHeaders
        return fetchResult
    }
}

private struct RedirectStubRunner: CommandRunner {
    let handler: @Sendable ([String], Data?) -> CommandOutput
    func run(_ path: String, _ args: [String], timeout: TimeInterval) -> CommandOutput {
        handler(args, nil)
    }
    func run(_ path: String, _ args: [String], stdin: Data?, timeout: TimeInterval) -> CommandOutput {
        handler(args, stdin)
    }
}

final class Phase2SubscriptionExportTests: XCTestCase {
    private var tmpDir: URL!
    private var paths: NukeroPaths!

    override func setUpWithError() throws {
        tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nukero-phase2-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        paths = NukeroPaths.under(root: tmpDir.path)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpDir)
    }

    func testHWIDDerivedFromOriginAndStrippedOnCrossOriginRedirect() throws {
        let deviceId = try SubscriptionHWID.loadOrCreateDeviceId(paths: paths)
        XCTAssertEqual(deviceId.count, 32)
        // Reload returns identical key
        XCTAssertEqual(try SubscriptionHWID.loadOrCreateDeviceId(paths: paths), deviceId)

        let u1 = URL(string: "https://panel.example.com/sub/token1")!
        let u2 = URL(string: "https://panel.example.com/sub/token2")!
        let u3 = URL(string: "https://other.example.com/sub/token1")!
        let h1 = SubscriptionHWID.deriveHWID(deviceId: deviceId, url: u1)
        let h2 = SubscriptionHWID.deriveHWID(deviceId: deviceId, url: u2)
        let h3 = SubscriptionHWID.deriveHWID(deviceId: deviceId, url: u3)
        XCTAssertEqual(h1, h2, "Same origin must yield identical HWID across re-imports")
        XCTAssertNotEqual(h1, h3, "Different origins must yield distinct HWIDs")
        XCTAssertNotNil(UUID(uuidString: h1))

        // SecretRedactor redacts x-hwid
        XCTAssertFalse(SecretRedactor.redact("X-HWID: \(h1)").contains(h1))

        // Cross-origin redirect strips X-HWID
        let recorder = StdinRecorder()
        let runner = RedirectStubRunner { _, stdin in
            let callIndex = recorder.append(String(decoding: stdin ?? Data(), as: UTF8.self))
            if callIndex == 0 {
                return CommandOutput(status: 0, stdout: "HTTP/1.1 302 Found\r\nLocation: https://cdn.example.net/list\r\n\r\n")
            }
            return CommandOutput(status: 0, stdout: "HTTP/1.1 200 OK\r\n\r\nok")
        }
        let res = SubscriptionFetcher.fetch(
            urlString: "https://panel.example.com/sub/abc",
            extraHeaders: [("X-HWID", h1), ("X-Device-OS", "macOS")],
            runner: runner,
            resolver: { _ in ["203.0.113.10"] }
        )
        _ = try res.get()
        let stdins = recorder.values
        XCTAssertEqual(stdins.count, 2)
        XCTAssertTrue(stdins[0].contains(h1))
        XCTAssertFalse(stdins[1].contains(h1), "X-HWID must be stripped on cross-origin redirect")
        XCTAssertTrue(stdins[1].contains("X-Device-OS: macOS"))
    }

    func testSubscriptionMetadataAndXrayJSONParsing() throws {
        let announceRaw = "base64:" + Data("Welcome \u{202E}user!".utf8).base64EncodedString()
        let xrayJSON = """
        {
          "remarks": "JSON Panel",
          "outbounds": [
            {
              "tag": "DE-1",
              "protocol": "vless",
              "settings": {
                "vnext": [{
                  "address": "203.0.113.44",
                  "port": 443,
                  "users": [{"id": "11111111-1111-4111-8111-111111111111", "encryption": "none"}]
                }]
              },
              "streamSettings": {"network": "tcp", "security": "tls"}
            },
            {"tag": "direct", "protocol": "freedom"}
          ]
        }
        """
        let parsed = try SubscriptionParser.parse(
            body: xrayJSON,
            headers: [
                "announce": announceRaw,
                "profile-web-page-url": "https://panel.example.com/account",
                "support-url": "http://insecure.example.com/help",
            ],
            fallbackName: "panel.example.com"
        )
        XCTAssertEqual(parsed.jsonConfigs.count, 1)
        XCTAssertEqual(parsed.announce, "Welcome user!")
        XCTAssertEqual(parsed.webPageUrl, "https://panel.example.com/account")
        XCTAssertNil(parsed.supportUrl, "Non-HTTPS support-url must be ignored")

        // Sing-box JSON still rejected
        let singboxJSON = #"{"outbounds":[{"type":"vless","tag":"p","server":"203.0.113.10","server_port":443}]}"#
        XCTAssertThrowsError(try SubscriptionParser.parse(body: singboxJSON, headers: [:], fallbackName: "x"))
    }

    func testBackgroundRefreshSetsNeedsReconnectAndMarksOrphaned() throws {
        let link1 = "vless://11111111-1111-4111-8111-111111111111@203.0.113.10:443?security=tls&sni=a.example.com#Alpha"
        let link1Updated = "vless://11111111-1111-4111-8111-111111111111@203.0.113.10:443?security=tls&sni=b.example.com#Alpha"
        let link2 = "vless://22222222-2222-4222-8222-222222222222@203.0.113.20:443?security=tls&sni=c.example.com#Beta"

        let prober = MockPhase2Prober(fetchResult: .success(SubscriptionFetchResult(
            statusCode: 200, headers: [:], body: link1
        )))
        let imp = SubscriptionCommands.importSubscription(
            rawInput: #"{"url":"https://panel.example.com/sub/xyz","sendHwid":true}"#,
            paths: paths, prober: prober
        )
        XCTAssertFalse(imp.isError)
        XCTAssertTrue(prober.lastHeaders.contains(where: { $0.0 == "X-HWID" }))
        let subId = try XCTUnwrap(imp.payload["subscriptionId"]?.stringValue)

        var store = try ServerStore.load(paths: paths)
        let alphaId = try XCTUnwrap(store["servers"]?.arrayValue?.first?.objectValue?["id"]?.stringValue)
        store["activeId"] = .string(alphaId)
        try ServerStore.save(store, paths: paths)

        // Background refresh with changed SNI -> sets needsReconnect without restarting daemon
        prober.fetchResult = .success(SubscriptionFetchResult(statusCode: 200, headers: [:], body: link1Updated))
        let bg1 = SubscriptionCommands.refreshSubscription(
            rawInput: #"{"id":"\#(subId)"}"#, background: true, paths: paths, prober: prober
        )
        XCTAssertFalse(bg1.isError)
        XCTAssertEqual(bg1.payload["needsReconnect"]?.boolValue, true)
        XCTAssertTrue(FileManager.default.fileExists(atPath: paths.needsReconnectPath))

        try FileManager.default.removeItem(atPath: paths.needsReconnectPath) // reboot

        // Background refresh where Alpha disappears -> Alpha marked orphaned and kept active
        prober.fetchResult = .success(SubscriptionFetchResult(statusCode: 200, headers: [:], body: link2))
        let bg2 = SubscriptionCommands.refreshSubscription(
            rawInput: #"{"id":"\#(subId)"}"#, background: true, paths: paths, prober: prober
        )
        XCTAssertFalse(bg2.isError)
        XCTAssertEqual(bg2.payload["needsReconnect"]?.boolValue, true)
        let pending = try ServerStore.load(paths: paths)
        let revision = try XCTUnwrap(pending["pendingConfigRevision"])
        try ServerStore.confirmApplied(pending, paths: paths)
        let applied = try ServerStore.load(paths: paths)
        XCTAssertNil(applied["pendingConfigRevision"])
        XCTAssertEqual(applied["appliedConfigRevision"], revision)
        let list = try ServerCommands.listServers(paths: paths, prober: prober)
        let alphaView = list.first(where: { $0["id"]?.stringValue == alphaId })
        XCTAssertEqual(alphaView?["orphaned"]?.boolValue, true)
        XCTAssertEqual(alphaView?["isActive"]?.boolValue, true)
    }

    func testServerExportAllThreeFormats() throws {
        let prober = MockPhase2Prober(fetchResult: .success(SubscriptionFetchResult(statusCode: 200, headers: [:], body: "")))
        let vless = try VlessURIParser.parse(
            "vless://11111111-1111-4111-8111-111111111111@203.0.113.10:443?security=tls&sni=example.com#VlessOne",
            prober: prober
        )
        let awgConf = """
        [Interface]
        PrivateKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
        Address = 10.8.0.2/32
        PostUp = echo hacked
        [Peer]
        PublicKey = BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=
        Endpoint = 203.0.113.20:51820
        AllowedIPs = 0.0.0.0/0
        """
        let awg = try ServerImport.parseServerText(awgConf, name: "WGNode", prober: prober).profile
        let jsonSrv = try ServerProfileBuilder.parseXrayServerJSON(
            [
                "remarks": .string("JsonNode"),
                "outbounds": .array([
                    .object([
                        "protocol": .string("vless"),
                        "settings": .object([
                            "vnext": .array([.object([
                                "address": .string("203.0.113.30"),
                                "port": .int(443),
                                "users": .array([.object(["id": .string("11111111-1111-4111-8111-111111111111"), "encryption": .string("none")])]),
                            ])]),
                        ]),
                        "streamSettings": .object(["network": .string("tcp"), "security": .string("none")]),
                    ]),
                ]),
            ],
            prober: prober
        )

        let store: [String: JSONValue] = [
            "servers": .array([.object(vless), .object(awg), .object(jsonSrv)]),
            "activeId": vless["id"]!,
        ]
        try ServerStore.save(store, paths: paths)

        let e1 = ServerCommands.exportServer(rawInput: #"{"id":"\#(vless["id"]!.stringValue!)"}"#, paths: paths)
        XCTAssertEqual(e1.payload["format"]?.stringValue, "uri")
        XCTAssertTrue((e1.payload["payload"]?.stringValue ?? "").hasPrefix("vless://"))

        let e2 = ServerCommands.exportServer(rawInput: #"{"id":"\#(awg["id"]!.stringValue!)"}"#, paths: paths)
        XCTAssertEqual(e2.payload["format"]?.stringValue, "awg-conf")
        let confOut = e2.payload["payload"]?.stringValue ?? ""
        XCTAssertTrue(confOut.contains("[Interface]"))
        XCTAssertFalse(confOut.contains("PostUp"))

        let e3 = ServerCommands.exportServer(rawInput: #"{"id":"\#(jsonSrv["id"]!.stringValue!)"}"#, paths: paths)
        XCTAssertEqual(e3.payload["format"]?.stringValue, "xray-json")
        let jsonOut = e3.payload["payload"]?.stringValue ?? ""
        XCTAssertTrue(jsonOut.contains("203.0.113.30"))
        XCTAssertFalse(jsonOut.contains("freedom"))
    }
}

/// Thread-safe log of the stdin each stubbed fetch received.
private final class StdinRecorder: @unchecked Sendable {
    private let lock = NSLock()
    private var stored: [String] = []

    /// Appends `value` and returns its zero-based call index.
    func append(_ value: String) -> Int {
        lock.lock()
        defer { lock.unlock() }
        stored.append(value)
        return stored.count - 1
    }

    var values: [String] {
        lock.lock()
        defer { lock.unlock() }
        return stored
    }
}
