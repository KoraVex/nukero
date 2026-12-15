import BypassProbeCore
import CoreRuntime
import Foundation
import ServerCore
import VPNGuardSchema
import XCTest

private final class UARecordingProber: BypassProbing, @unchecked Sendable {
    var fetchResult: Result<SubscriptionFetchResult, Error>
    var userAgents: [SubscriptionUserAgent] = []

    init(_ result: Result<SubscriptionFetchResult, Error>) { fetchResult = result }

    func resolveHostIPv4(_ host: String) -> [String] { ["203.0.113.10"] }
    func physicalDefaultInterface() -> String? { "en0" }

    func fetchSubscriptionViaUnprivilegedWorker(
        url: String,
        userAgent: SubscriptionUserAgent,
        extraHeaders: [(String, String)],
        timeout: TimeInterval
    ) -> Result<SubscriptionFetchResult, Error> {
        userAgents.append(userAgent)
        return fetchResult
    }
}

private struct CapturingCurlRunner: CommandRunner {
    final class Box: @unchecked Sendable { var configs: [String] = [] }
    let box = Box()
    func run(_ path: String, _ args: [String], timeout: TimeInterval) -> CommandOutput {
        CommandOutput(status: 0, stdout: "")
    }
    func run(_ path: String, _ args: [String], stdin: Data?, timeout: TimeInterval) -> CommandOutput {
        box.configs.append(String(decoding: stdin ?? Data(), as: UTF8.self))
        return CommandOutput(status: 0, stdout: "HTTP/2 200\r\nprofile-title: Example\r\n\r\nbody")
    }
}

final class SubscriptionUserAgentTests: XCTestCase {
    private var tmpDir: URL!
    private var paths: VPNGuardPaths!

    private let link1 = "vless://11111111-1111-4111-8111-111111111111@203.0.113.10:443?security=tls&sni=a.example.com#Alpha"
    private let link2 = "vless://22222222-2222-4222-8222-222222222222@203.0.113.20:443?security=tls&sni=b.example.com#Beta"

    override func setUpWithError() throws {
        tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vpnguard-ua-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        paths = VPNGuardPaths.under(root: tmpDir.path)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpDir)
    }

    private func okProber(_ links: [String], headers: [String: String] = [:]) -> UARecordingProber {
        UARecordingProber(.success(SubscriptionFetchResult(
            statusCode: 200,
            headers: headers,
            body: Data(links.joined(separator: "\n").utf8).base64EncodedString()
        )))
    }

    private func storedSub() -> [String: JSONValue] {
        let store = ServerStore.load(paths: paths, persistIfMigrated: false)
        return (store["subscriptions"]?.arrayValue ?? []).first?.objectValue ?? [:]
    }

    // MARK: - Closed list

    func testParseAcceptsListAndDefaultsWhenAbsent() throws {
        XCTAssertEqual(try SubscriptionUserAgent.parse(nil), .vpnguard)
        XCTAssertEqual(try SubscriptionUserAgent.parse("  "), .vpnguard)
        XCTAssertEqual(try SubscriptionUserAgent.parse("v2rayNG"), .v2rayng)
        XCTAssertEqual(try SubscriptionUserAgent.parse("v2rayn"), .v2rayn)
        XCTAssertThrowsError(try SubscriptionUserAgent.parse("Happ/1.0"))
        XCTAssertThrowsError(try SubscriptionUserAgent.parse("clash-verge"))
        XCTAssertThrowsError(try SubscriptionUserAgent.parse("x\r\nX-Evil: 1"))
    }

    func testEveryHeaderValueIsSingleLineAndExcludesForbiddenClients() {
        for option in SubscriptionUserAgent.allCases {
            let value = option.headerValue
            XCTAssertFalse(value.contains("\r") || value.contains("\n") || value.contains("\""))
            let lower = value.lowercased()
            for banned in ["happ", "clash", "sing-box", "mozilla", "stash"] {
                XCTAssertFalse(lower.contains(banned), value)
            }
        }
        XCTAssertTrue(SubscriptionUserAgent.vpnguard.headerValue.hasPrefix("VPNGuard/"))
    }

    // MARK: - Import

    func testImportRejectsUnknownIdWithoutFetching() {
        let prober = okProber([link1])
        let res = SubscriptionCommands.importSubscription(
            rawInput: #"{"url":"https://panel.example.com/sub/x","userAgent":"Happ/1.0"}"#,
            paths: paths,
            prober: prober
        )
        XCTAssertTrue(res.isError)
        XCTAssertTrue(prober.userAgents.isEmpty, "an invalid id must never reach the fetcher")
        XCTAssertTrue(storedSub().isEmpty)
    }

    func testImportPassesChosenUserAgentAndStoresIt() {
        let prober = okProber([link1])
        let res = SubscriptionCommands.importSubscription(
            rawInput: #"{"url":"https://panel.example.com/sub/x","userAgent":"v2rayng"}"#,
            paths: paths,
            prober: prober
        )
        XCTAssertFalse(res.isError, "\(res.payload)")
        XCTAssertEqual(prober.userAgents, [.v2rayng])
        XCTAssertEqual(storedSub()["userAgent"]?.stringValue, "v2rayng")
        let list = SubscriptionCommands.listSubscriptions(paths: paths)
        XCTAssertEqual(list.first?["userAgent"]?.stringValue, "v2rayng")
    }

    func testImportWithoutFieldUsesDefaultAndStoresNothing() {
        let prober = okProber([link1])
        let res = SubscriptionCommands.importSubscription(
            rawInput: #"{"url":"https://panel.example.com/sub/x"}"#,
            paths: paths,
            prober: prober
        )
        XCTAssertFalse(res.isError)
        XCTAssertEqual(prober.userAgents, [.vpnguard])
        XCTAssertNil(storedSub()["userAgent"], "absent key == default keeps servers.json unchanged for old setups")
        XCTAssertEqual(SubscriptionCommands.listSubscriptions(paths: paths).first?["userAgent"]?.stringValue, "vpnguard")
    }

    func testImportAppliesProfileTitleHeader() {
        let prober = okProber([link1], headers: ["profile-title": "Panel Title", "profile-update-interval": "6"])
        let res = SubscriptionCommands.importSubscription(
            rawInput: #"{"url":"https://panel.example.com/sub/x"}"#,
            paths: paths,
            prober: prober
        )
        XCTAssertFalse(res.isError)
        let sub = storedSub()
        XCTAssertEqual(sub["name"]?.stringValue, "Panel Title")
        XCTAssertEqual(sub["updateIntervalHours"]?.intValue, 6)
    }

    // MARK: - Refresh (manual / background / change)

    private func importOne(userAgent: String? = nil) throws -> String {
        let prober = okProber([link1])
        let ua = userAgent.map { #","userAgent":"\#($0)""# } ?? ""
        let res = SubscriptionCommands.importSubscription(
            rawInput: #"{"url":"https://panel.example.com/sub/x"\#(ua)}"#,
            paths: paths,
            prober: prober
        )
        XCTAssertFalse(res.isError, "\(res.payload)")
        return res.payload["subscriptionId"]?.stringValue ?? ""
    }

    func testRefreshUsesStoredUserAgentManualAndBackground() throws {
        let id = try importOne(userAgent: "v2rayn")
        let prober = okProber([link1, link2])
        let manual = SubscriptionCommands.refreshSubscription(rawInput: #"{"id":"\#(id)"}"#, paths: paths, prober: prober)
        XCTAssertFalse(manual.isError, "\(manual.payload)")
        let background = SubscriptionCommands.refreshSubscription(
            rawInput: #"{"id":"\#(id)"}"#, background: true, paths: paths, prober: prober
        )
        XCTAssertFalse(background.isError, "\(background.payload)")
        XCTAssertEqual(prober.userAgents, [.v2rayn, .v2rayn])
        XCTAssertEqual(storedSub()["userAgent"]?.stringValue, "v2rayn")
    }

    func testRefreshWithNewUserAgentReloadsAndPersists() throws {
        let id = try importOne()
        let prober = okProber([link1, link2])
        let res = SubscriptionCommands.refreshSubscription(
            rawInput: #"{"id":"\#(id)","userAgent":"v2rayng"}"#, paths: paths, prober: prober
        )
        XCTAssertFalse(res.isError, "\(res.payload)")
        XCTAssertEqual(res.payload["addedCount"]?.intValue, 1)
        XCTAssertEqual(prober.userAgents, [.v2rayng])
        XCTAssertEqual(storedSub()["userAgent"]?.stringValue, "v2rayng")

        // Switching back to the default drops the key again.
        let back = SubscriptionCommands.refreshSubscription(
            rawInput: #"{"id":"\#(id)","userAgent":"vpnguard"}"#, paths: paths, prober: prober
        )
        XCTAssertFalse(back.isError)
        XCTAssertNil(storedSub()["userAgent"])
    }

    func testFailedChangeKeepsOldListAndOldUserAgent() throws {
        let id = try importOne(userAgent: "v2rayn")
        let before = ServerStore.load(paths: paths, persistIfMigrated: false)["servers"]?.arrayValue?.count

        for body in ["", "<!doctype html><html><body>blocked</body></html>", "proxies:\n - name: a"] {
            let prober = UARecordingProber(.success(SubscriptionFetchResult(statusCode: 200, headers: [:], body: body)))
            let res = SubscriptionCommands.refreshSubscription(
                rawInput: #"{"id":"\#(id)","userAgent":"v2rayng"}"#, paths: paths, prober: prober
            )
            XCTAssertTrue(res.isError)
            XCTAssertEqual(storedSub()["userAgent"]?.stringValue, "v2rayn", "failed attempt must not store the new id")
            XCTAssertEqual(ServerStore.load(paths: paths, persistIfMigrated: false)["servers"]?.arrayValue?.count, before)
        }

        // Unknown id: rejected before any fetch.
        let prober = okProber([link1])
        let bad = SubscriptionCommands.refreshSubscription(
            rawInput: #"{"id":"\#(id)","userAgent":"Happ/1"}"#, paths: paths, prober: prober
        )
        XCTAssertTrue(bad.isError)
        XCTAssertTrue(prober.userAgents.isEmpty)
    }

    func testFormatErrorsSuggestAnotherUserAgent() throws {
        let id = try importOne()
        let prober = UARecordingProber(.success(SubscriptionFetchResult(
            statusCode: 200, headers: [:], body: "<html><body>login</body></html>"
        )))
        let res = SubscriptionCommands.refreshSubscription(rawInput: #"{"id":"\#(id)"}"#, paths: paths, prober: prober)
        XCTAssertTrue(res.isError)
        XCTAssertTrue((res.payload["message"]?.stringValue ?? "").contains(SubscriptionUserAgent.errorHint))
    }

    func testRefreshAppliesProfileUpdateIntervalHeader() throws {
        let id = try importOne()
        let prober = okProber([link1], headers: ["profile-update-interval": "3"])
        _ = SubscriptionCommands.refreshSubscription(rawInput: #"{"id":"\#(id)"}"#, paths: paths, prober: prober)
        XCTAssertEqual(storedSub()["updateIntervalHours"]?.intValue, 3)
    }

    func testStoredUnknownIdFallsBackToDefault() throws {
        let id = try importOne()
        var store = ServerStore.load(paths: paths, persistIfMigrated: false)
        var subs = store["subscriptions"]?.arrayValue ?? []
        var obj = subs[0].objectValue ?? [:]
        obj["userAgent"] = .string("hand-edited")
        subs[0] = .object(obj)
        store["subscriptions"] = .array(subs)
        try ServerStore.save(store, paths: paths)

        let prober = okProber([link1])
        let res = SubscriptionCommands.refreshSubscription(rawInput: #"{"id":"\#(id)"}"#, paths: paths, prober: prober)
        XCTAssertFalse(res.isError)
        XCTAssertEqual(prober.userAgents, [.vpnguard])
    }

    // MARK: - Schema compatibility

    func testSubscriptionInfoDecodesWithoutUserAgent() throws {
        let json = #"{"id":"a","name":"n","urlHost":"panel.example.com","updatedAt":1}"#
        let info = try JSONDecoder().decode(SubscriptionInfo.self, from: Data(json.utf8))
        XCTAssertEqual(info.userAgent, "vpnguard")
        let withUA = #"{"id":"a","name":"n","urlHost":"panel.example.com","updatedAt":1,"userAgent":"v2rayng"}"#
        XCTAssertEqual(try JSONDecoder().decode(SubscriptionInfo.self, from: Data(withUA.utf8)).userAgent, "v2rayng")
    }

    // MARK: - Worker

    func testWorkerRejectsUnknownUserAgentAndSendsListedOne() throws {
        let runner = CapturingCurlRunner()
        let bad = ProbeWorker.execute(
            requestJSON: #"{"op":"fetchSubscription","url":"https://203.0.113.5/sub","userAgent":"Happ/1.0\r\nX: y"}"#,
            runner: runner
        )
        XCTAssertEqual(bad.objectValue?["ok"]?.boolValue, false)
        XCTAssertTrue(runner.box.configs.isEmpty)

        let good = ProbeWorker.execute(
            requestJSON: #"{"op":"fetchSubscription","url":"https://203.0.113.5/sub","userAgent":"v2rayng"}"#,
            runner: runner
        )
        XCTAssertEqual(good.objectValue?["ok"]?.boolValue, true, "\(good)")
        XCTAssertTrue(runner.box.configs.first?.contains("user-agent = \"\(SubscriptionUserAgent.v2rayng.headerValue)\"") == true)
    }
}
