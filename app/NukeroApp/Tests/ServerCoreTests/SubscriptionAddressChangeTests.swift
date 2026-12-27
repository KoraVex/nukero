import BypassProbeCore
import CoreRuntime
import Foundation
import NukeroSchema
import ServerCore
import XCTest

/// Answers per URL; records every URL fetched so a test can prove what was (not) contacted.
private final class URLMapProber: BypassProbing, @unchecked Sendable {
    var responses: [String: Result<SubscriptionFetchResult, Error>] = [:]
    var fetched: [String] = []

    func resolveHostIPv4(_ host: String) -> [String] { ["203.0.113.10"] }

    func fetchSubscriptionViaUnprivilegedWorker(
        url: String, userAgent: SubscriptionUserAgent, extraHeaders: [(String, String)], timeout: TimeInterval
    ) -> Result<SubscriptionFetchResult, Error> {
        fetched.append(url)
        return responses[url] ?? .failure(URLError(.timedOut))
    }
}

final class SubscriptionAddressChangeTests: XCTestCase {
    private var tmpDir: URL!
    private var paths: NukeroPaths!
    private let oldURL = "https://old.example.com/sub/token-old"
    private let newURL = "https://new.example.com/sub/token-new"
    private let backupURL = "https://backup.example.net/sub/token-old"
    private let link = "vless://11111111-1111-4111-8111-111111111111@203.0.113.10:443?security=tls&sni=a.example.com#Alpha"

    override func setUpWithError() throws {
        tmpDir = FileManager.default.temporaryDirectory.appendingPathComponent("nukero-subaddr-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        paths = NukeroPaths.under(root: tmpDir.path)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpDir)
    }

    private func ok(_ headers: [String: String] = [:], body: String? = nil) -> Result<SubscriptionFetchResult, Error> {
        .success(SubscriptionFetchResult(statusCode: 200, headers: headers, body: body ?? link + "\n"))
    }

    private func importSub(_ prober: URLMapProber) throws -> String {
        let res = SubscriptionCommands.importSubscription(rawInput: #"{"url":"\#(oldURL)","name":"S"}"#, paths: paths, prober: prober)
        XCTAssertFalse(res.isError, "\(res.payload)")
        return try XCTUnwrap(res.payload["subscriptionId"]?.stringValue)
    }

    private func subRecord() throws -> [String: JSONValue] {
        let store = try ServerStore.load(paths: paths)
        return store["subscriptions"]?.arrayValue?.first?.objectValue ?? [:]
    }

    private func refresh(_ subId: String, _ extra: String = "", _ prober: URLMapProber) -> ServerCommands.CommandOutput {
        SubscriptionCommands.refreshSubscription(rawInput: #"{"id":"\#(subId)"\#(extra)}"#, paths: paths, prober: prober)
    }

    func testParserReadsHeadersAndBodyDirectivesHeaderFirst() throws {
        let parsed = try SubscriptionParser.parse(
            body: "#new-url: https://body.example.com/x\n#fallback-url: https://fb.example.com/x\n#new-domain: ignored.example.com\n\(link)\n",
            headers: ["New-Url": newURL],
            fallbackName: "S"
        )
        XCTAssertEqual(parsed.newURL, newURL)
        XCTAssertEqual(parsed.fallbackURL, "https://fb.example.com/x")
        XCTAssertEqual(parsed.newDomain, "ignored.example.com")
        XCTAssertEqual(parsed.links, [link])

        let unsafe = try SubscriptionParser.parse(
            body: link, headers: ["new-url": "http://new.example.com/sub", "fallback-url": "https://127.0.0.1/sub", "new-domain": "evil.local"],
            fallbackName: "S")
        XCTAssertNil(unsafe.newURL)
        XCTAssertNil(unsafe.fallbackURL)
        XCTAssertNil(unsafe.newDomain)
        XCTAssertEqual(SubscriptionParser.url(oldURL, withDomain: "new.example.com:8443"), "https://new.example.com:8443/sub/token-old")
    }

    func testNewURLIsOnlyProposedAndListShowsHostOnly() throws {
        let prober = URLMapProber()
        prober.responses[oldURL] = ok(["new-url": newURL])
        let subId = try importSub(prober)
        XCTAssertEqual(try subRecord()["url"]?.stringValue, oldURL, "a proposal never switches by itself")
        XCTAssertEqual(try subRecord()["pendingUrl"]?.stringValue, newURL)

        _ = refresh(subId, "", prober)
        XCTAssertEqual(try subRecord()["url"]?.stringValue, oldURL)
        XCTAssertFalse(prober.fetched.contains(newURL), "the proposed address is not contacted before the owner agrees")

        let list = try SubscriptionCommands.listSubscriptions(paths: paths)
        XCTAssertEqual(list.first?["pendingUrlHost"]?.stringValue, "new.example.com")
        let listJSON = String(decoding: try JSONValue.array(list).encodeData(), as: UTF8.self)
        XCTAssertFalse(listJSON.contains("token-new"))
    }

    func testAcceptSwitchesOnlyAfterTheNewAddressAnswers() throws {
        let prober = URLMapProber()
        prober.responses[oldURL] = ok(["new-url": newURL])
        let subId = try importSub(prober)

        // New address down: nothing switches.
        let failed = refresh(subId, #","urlChange":"accept""#, prober)
        XCTAssertTrue(failed.isError)
        XCTAssertEqual(try subRecord()["url"]?.stringValue, oldURL)
        XCTAssertEqual(try subRecord()["pendingUrl"]?.stringValue, newURL)

        // New address answers with a valid list: switch.
        prober.responses[newURL] = ok()
        let res = refresh(subId, #","urlChange":"accept""#, prober)
        XCTAssertFalse(res.isError, "\(res.payload)")
        XCTAssertEqual(res.payload["switchedAddress"]?.boolValue, true)
        XCTAssertEqual(try subRecord()["url"]?.stringValue, newURL)
        XCTAssertNil(try subRecord()["pendingUrl"])
        XCTAssertEqual(try subRecord()["urlHost"]?.stringValue, "new.example.com")
    }

    func testDeclinedProposalIsNotShownAgainUntilItChanges() throws {
        let prober = URLMapProber()
        prober.responses[oldURL] = ok(["new-url": newURL])
        let subId = try importSub(prober)
        XCTAssertFalse(refresh(subId, #","urlChange":"decline""#, prober).isError)
        XCTAssertNil(try subRecord()["pendingUrl"])
        _ = refresh(subId, "", prober)
        XCTAssertNil(try subRecord()["pendingUrl"], "the same declined address is not proposed again")

        prober.responses[oldURL] = ok(["new-domain": "other.example.com"])
        _ = refresh(subId, "", prober)
        XCTAssertEqual(try subRecord()["pendingUrl"]?.stringValue, "https://other.example.com/sub/token-old")
    }

    func testFallbackIsUsedOnlyAfterApprovalAndNeverReplacesTheAddress() throws {
        let prober = URLMapProber()
        prober.responses[oldURL] = ok(["fallback-url": backupURL])
        prober.responses[backupURL] = ok()
        let subId = try importSub(prober)
        XCTAssertEqual(try subRecord()["pendingFallbackUrl"]?.stringValue, backupURL)

        // Main address down, fallback only proposed: not used.
        prober.responses[oldURL] = .failure(URLError(.timedOut))
        XCTAssertTrue(refresh(subId, "", prober).isError)
        XCTAssertFalse(prober.fetched.contains(backupURL))

        XCTAssertFalse(refresh(subId, #","fallback":"accept""#, prober).isError)
        XCTAssertEqual(try subRecord()["fallbackUrl"]?.stringValue, backupURL)
        XCTAssertNil(try subRecord()["pendingFallbackUrl"])

        let initialCount = prober.fetched.count
        for allowed in 0...1 {
            let result = SubscriptionCommands.refreshSubscription(
                rawInput: #"{"id":"\#(subId)"}"#, background: true,
                canFetch: { prober.fetched.count - initialCount < allowed },
                paths: paths, prober: prober
            )
            XCTAssertTrue(result.isError)
            XCTAssertEqual(prober.fetched.count, initialCount + allowed)
            XCTAssertFalse(prober.fetched.contains(backupURL))
        }

        let res = refresh(subId, "", prober)
        XCTAssertFalse(res.isError, "\(res.payload)")
        XCTAssertEqual(res.payload["usedFallback"]?.boolValue, true)
        XCTAssertEqual(try subRecord()["url"]?.stringValue, oldURL, "a fallback never becomes the main address")
    }

    func testRejectsUnknownDecisionsAndAcceptWithoutProposal() throws {
        let prober = URLMapProber()
        prober.responses[oldURL] = ok()
        let subId = try importSub(prober)
        XCTAssertTrue(refresh(subId, #","urlChange":"yes""#, prober).isError)
        XCTAssertTrue(refresh(subId, #","urlChange":"accept""#, prober).isError)
        XCTAssertTrue(refresh(subId, #","fallback":"accept""#, prober).isError)
    }

    func testRedactorHidesStoredAddresses() {
        let line = #"{"pendingUrl":"https://new.example.com/sub/token-new","fallbackUrl":"https://b.example.com/x"}"#
        let redacted = SecretRedactor.redact(line)
        XCTAssertFalse(redacted.contains("token-new"))
        XCTAssertFalse(redacted.contains("b.example.com/x"))
    }
}
