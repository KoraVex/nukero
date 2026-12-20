import BypassProbeCore
import CoreRuntime
import Foundation
import ServerCore
import NukeroSchema
import XCTest

private final class MockSubscriptionProber: BypassProbing, @unchecked Sendable {
    var fetchResult: Result<SubscriptionFetchResult, Error>
    var userAgents: [SubscriptionUserAgent] = []
    var duringFetch: (() -> Void)?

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
        userAgents.append(userAgent)
        duringFetch?()
        return fetchResult
    }
}

final class SubscriptionTests: XCTestCase {
    private var tmpDir: URL!
    private var paths: NukeroPaths!

    override func setUpWithError() throws {
        tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nukero-sub-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        paths = NukeroPaths.under(root: tmpDir.path)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpDir)
    }

    func testSSRFValidatorRejectsUnsafeSchemesHostsAndIPs() throws {
        for badURL in [
            "http://example.com/sub",
            "file:///etc/passwd",
            "ftp://example.com/sub",
            "https://user:pass@example.com/sub",
            "https://localhost/sub",
            "https://router.local/sub",
            "https://127.0.0.1/sub",
            "https://10.0.0.1/sub",
            "https://100.64.0.1/sub",
            "https://172.16.5.1/sub",
            "https://192.168.1.1/sub",
            "https://169.254.169.254/latest/meta-data",
            "https://[::1]/sub",
            "https://[fe80::1]/sub",
            "https://[fc00::1]/sub",
            "https://[::ffff:127.0.0.1]/sub",
        ] {
            XCTAssertThrowsError(try SubscriptionSSRF.validateURL(badURL), "Should reject \(badURL)")
        }

        XCTAssertNoThrow(try SubscriptionSSRF.validateURL("https://sub.example.com/api/v1/sub/abc123"))
        XCTAssertFalse(SubscriptionSSRF.isForbiddenIP("203.0.113.42"))
        XCTAssertTrue(SubscriptionSSRF.isForbiddenIP("::ffff:192.168.0.1"))
        XCTAssertTrue(SubscriptionSSRF.isForbiddenIP("0.0.0.0"))
        XCTAssertTrue(SubscriptionSSRF.isForbiddenIP("224.0.0.1"))
    }

    func testSubscriptionParserBase64HeadersAndUnsupportedFormats() throws {
        let link1 = "vless://11111111-1111-4111-8111-111111111111@203.0.113.10:443?security=tls&sni=example.com#NodeOne"
        let link2 = "vless://22222222-2222-4222-8222-222222222222@203.0.113.20:443?security=tls&sni=example.com#NodeTwo"
        let b64 = Data("\(link1)\n\(link2)\n".utf8).base64EncodedString()
            .replacingOccurrences(of: "=", with: "") // unpadded

        let titleB64 = Data("My Provider".utf8).base64EncodedString()
        let parsed = try SubscriptionParser.parse(
            body: b64,
            headers: [
                "Subscription-Userinfo": "upload=1024; download=2048; total=1073741824; expire=1800000000",
                "Profile-Update-Interval": "12",
                "Profile-Title": "base64:\(titleB64)",
            ],
            fallbackName: "sub.example.com"
        )

        XCTAssertEqual(parsed.name, "My Provider")
        XCTAssertEqual(parsed.updateIntervalHours, 12)
        XCTAssertEqual(parsed.links.count, 2)
        XCTAssertEqual(parsed.userInfo?.upload, 1024)
        XCTAssertEqual(parsed.userInfo?.download, 2048)
        XCTAssertEqual(parsed.userInfo?.total, 1_073_741_824)
        XCTAssertEqual(parsed.userInfo?.expire, 1_800_000_000)

        // Reject HTML, Clash YAML, sing-box JSON, empty
        XCTAssertThrowsError(try SubscriptionParser.parse(body: "<!DOCTYPE html><html>err</html>", headers: [:], fallbackName: "x"))
        XCTAssertThrowsError(try SubscriptionParser.parse(body: "proxies:\n  - name: a\n", headers: [:], fallbackName: "x"))
        XCTAssertThrowsError(try SubscriptionParser.parse(body: "{\"outbounds\": []}", headers: [:], fallbackName: "x"))
        XCTAssertThrowsError(try SubscriptionParser.parse(body: "   \n ", headers: [:], fallbackName: "x"))
    }

    func testSubscriptionImportRefreshDetachActiveAndDelete() throws {
        let link1 = "vless://11111111-1111-4111-8111-111111111111@203.0.113.10:443?security=tls&sni=a.example.com#Alpha"
        let link2 = "vless://22222222-2222-4222-8222-222222222222@203.0.113.20:443?security=tls&sni=b.example.com#Beta"
        let link3 = "vless://33333333-3333-4333-8333-333333333333@203.0.113.30:443?security=tls&sni=c.example.com#Gamma"

        let prober = MockSubscriptionProber(fetchResult: .success(SubscriptionFetchResult(
            statusCode: 200,
            headers: ["subscription-userinfo": "upload=10; download=20; total=100; expire=1900000000"],
            body: Data("\(link1)\n\(link2)\n".utf8).base64EncodedString()
        )))

        // 1. Import
        let importRes = SubscriptionCommands.importSubscription(
            rawInput: #"{"url":"https://panel.example.com/sub/secret-token-xyz","name":"TestSub"}"#,
            paths: paths,
            prober: prober
        )
        XCTAssertFalse(importRes.isError, "\(importRes.payload)")
        let subId = importRes.payload["subscriptionId"]?.stringValue ?? ""
        XCTAssertFalse(subId.isEmpty)
        XCTAssertEqual(importRes.payload["importedCount"]?.intValue, 2)

        // 2. sub-list never exposes raw URL/token
        let list = try SubscriptionCommands.listSubscriptions(paths: paths)
        XCTAssertEqual(list.count, 1)
        let listJSON = String(decoding: try JSONValue.array(list).encodeData(), as: UTF8.self)
        XCTAssertFalse(listJSON.contains("secret-token-xyz"))
        XCTAssertEqual(list[0]["urlHost"]?.stringValue, "panel.example.com")
        XCTAssertEqual(list[0]["serverCount"]?.intValue, 2)

        // Mark Alpha as active & preferred, and rename Beta
        var store = try ServerStore.load(paths: paths)
        var servers = (store["servers"]?.arrayValue ?? []).compactMap { $0.objectValue }
        let alphaId = servers.first(where: { $0["host"]?.stringValue == "203.0.113.10" })?["id"]?.stringValue ?? ""
        let betaIdx = servers.firstIndex(where: { $0["host"]?.stringValue == "203.0.113.20" })!
        let betaId = servers[betaIdx]["id"]?.stringValue ?? ""
        servers[betaIdx]["name"] = .string("My Custom Beta")
        store["servers"] = .array(servers.map(JSONValue.object))
        store["activeId"] = .string(alphaId)
        store["preferredId"] = .string(alphaId)
        try ServerStore.save(store, paths: paths)

        // 3. Refresh: Alpha disappears (must be detached, NOT deleted!), Beta stays (keeps id + custom name), Gamma added
        prober.fetchResult = .success(SubscriptionFetchResult(
            statusCode: 200,
            headers: [:],
            body: Data("\(link2)\n\(link3)\n".utf8).base64EncodedString()
        ))
        let refreshRes = SubscriptionCommands.refreshSubscription(
            rawInput: #"{"id":"\#(subId)"}"#,
            paths: paths,
            prober: prober
        )
        XCTAssertFalse(refreshRes.isError, "\(refreshRes.payload)")
        XCTAssertEqual(refreshRes.payload["addedCount"]?.intValue, 1)
        XCTAssertEqual(refreshRes.payload["updatedCount"]?.intValue, 1)
        XCTAssertEqual(refreshRes.payload["detachedCount"]?.intValue, 1)

        let afterRefresh = try ServerStore.load(paths: paths)
        XCTAssertEqual(afterRefresh["preferredId"]?.stringValue, alphaId, "preferredId must never change on refresh")
        let afterServers = (afterRefresh["servers"]?.arrayValue ?? []).compactMap { $0.objectValue }
        XCTAssertEqual(afterServers.count, 3)
        let detachedAlpha = afterServers.first(where: { $0["id"]?.stringValue == alphaId })
        XCTAssertNotNil(detachedAlpha)
        XCTAssertNil(detachedAlpha?["subscriptionId"])
        let keptBeta = afterServers.first(where: { $0["id"]?.stringValue == betaId })
        XCTAssertEqual(keptBeta?["name"]?.stringValue, "My Custom Beta")

        // 4. Empty response on refresh must NOT wipe existing servers
        prober.fetchResult = .success(SubscriptionFetchResult(statusCode: 200, headers: [:], body: ""))
        let badRefresh = SubscriptionCommands.refreshSubscription(
            rawInput: #"{"id":"\#(subId)"}"#,
            paths: paths,
            prober: prober
        )
        XCTAssertTrue(badRefresh.isError)
        XCTAssertEqual(try ServerStore.load(paths: paths)["servers"]?.arrayValue?.count, 3)

        // 5. Delete subscription removes Beta & Gamma, keeps detached Alpha
        let delRes = SubscriptionCommands.deleteSubscription(rawInput: #"{"id":"\#(subId)"}"#, paths: paths)
        XCTAssertFalse(delRes.isError)
        XCTAssertEqual(delRes.payload["removedCount"]?.intValue, 2)
        XCTAssertEqual(try ServerStore.load(paths: paths)["servers"]?.arrayValue?.count, 1)
        XCTAssertEqual(try SubscriptionCommands.listSubscriptions(paths: paths).count, 0)
    }
}

extension SubscriptionTests {
    func testOlderResponseCannotOverwriteNewerRefresh() throws {
        let link = "vless://11111111-1111-4111-8111-111111111111@203.0.113.10:443?security=tls&sni=a.example.com#Test"
        func stub(_ sni: String) -> MockSubscriptionProber {
            MockSubscriptionProber(fetchResult: .success(SubscriptionFetchResult(
                statusCode: 200, headers: [:], body: link.replacingOccurrences(of: "a.example.com", with: sni))))
        }
        let first = stub("old.example.com")
        let imported = SubscriptionCommands.importSubscription(
            rawInput: #"{"url":"https://panel.example.com/sub/example"}"#, paths: paths, prober: first)
        let id = try XCTUnwrap(imported.payload["subscriptionId"]?.stringValue)
        let request = #"{"id":"\#(id)"}"#
        let file = URL(fileURLWithPath: paths.serversFilePath)
        var committed: Data?
        first.duringFetch = { [self] in
            let newer = SubscriptionCommands.refreshSubscription(
                rawInput: request, background: true, paths: paths, prober: stub("new.example.com"))
            XCTAssertFalse(newer.isError)
            committed = try? Data(contentsOf: file)
        }
        let stale = SubscriptionCommands.refreshSubscription(
            rawInput: request, background: true, paths: paths, prober: first)
        XCTAssertTrue(stale.isError)
        XCTAssertNotNil(committed)
        XCTAssertEqual(try Data(contentsOf: file), committed)
    }
}
