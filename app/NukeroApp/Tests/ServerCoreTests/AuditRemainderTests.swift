import BypassProbeCore
import CoreRuntime
import Foundation
@testable import ServerCore
import RoutingCore
import StateCore
import SysNetCore
import NukeroSchema
import XCTest

private final class RecordingProber: BypassProbing, @unchecked Sendable {
    var body: String
    var headerCalls: [[(String, String)]] = []
    /// URL-test outcome by probe-id suffix (`antidpi-candidate` / `antidpi-baseline`); absent → no result.
    var reachableBySuffix: [String: Bool] = [:]
    var pingedBatches: [[[String: JSONValue]]] = []
    init(body: String) { self.body = body }
    func pingServersViaGID890(servers: [[String: JSONValue]], timeout: TimeInterval, settings: PingSettings?) -> [ProbeServerResult] {
        pingedBatches.append(servers)
        return servers.compactMap { srv in
            let id = srv["id"]?.stringValue ?? ""
            guard let suffix = id.split(separator: "#").last, let ok = reachableBySuffix[String(suffix)] else { return nil }
            return ProbeServerResult(id: id, name: "", host: "", ip: nil, port: 443,
                                     latencyMs: ok ? 80 : nil, reachable: ok, error: ok ? nil : "timeout")
        }
    }
    func resolveHostIPv4(_ host: String) -> [String] { ["203.0.113.10"] }
    func fetchSubscriptionViaUnprivilegedWorker(
        url: String,
        userAgent: SubscriptionUserAgent,
        extraHeaders: [(String, String)],
        timeout: TimeInterval
    ) -> Result<SubscriptionFetchResult, Error> {
        headerCalls.append(extraHeaders)
        return .success(SubscriptionFetchResult(statusCode: 200, headers: [:], body: body))
    }
}

/// Accepts every `xray run -test` (unit tests must not depend on the installed binary).
private struct AcceptAllRunner: CommandRunner {
    func run(_ path: String, _ args: [String], timeout: TimeInterval) -> CommandOutput {
        CommandOutput(status: 0, stdout: "Configuration OK.")
    }
    func run(_ path: String, _ args: [String], stdin: Data?, timeout: TimeInterval) -> CommandOutput {
        CommandOutput(status: 0, stdout: "Configuration OK.")
    }
}

final class AuditRemainderTests: XCTestCase {
    private var tmpDir: URL!
    private var paths: NukeroPaths!

    private let alpha = "vless://11111111-1111-4111-8111-111111111111@203.0.113.10:443?security=tls&sni=a.example.com#Alpha"
    private let beta = "vless://22222222-2222-4222-8222-222222222222@203.0.113.20:443?security=tls&sni=c.example.com#Beta"

    override func setUpWithError() throws {
        tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("nukero-audit-rem-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        paths = NukeroPaths.under(root: tmpDir.path)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpDir)
    }

    // MARK: - Subscription fetch headers

    func testHeaderlessFetchRoutesThroughTheSingleRequirement() {
        let prober = RecordingProber(body: "")
        _ = prober.fetchSubscriptionViaUnprivilegedWorker(url: "https://panel.example.com/sub/x", timeout: 1)
        _ = prober.fetchSubscriptionViaUnprivilegedWorker(
            url: "https://panel.example.com/sub/x", extraHeaders: [("X-HWID", "h")], timeout: 1
        )
        XCTAssertEqual(prober.headerCalls.count, 2, "both overloads must reach the conformer's implementation")
        XCTAssertTrue(prober.headerCalls[0].isEmpty)
        XCTAssertEqual(prober.headerCalls[1].first?.0, "X-HWID")
    }

    // MARK: - device_id

    func testDeviceIdIsWriteOnceUnderConcurrency() throws {
        let p = paths!
        var results = [Data](repeating: Data(), count: 16)
        let lock = NSLock()
        DispatchQueue.concurrentPerform(iterations: 16) { i in
            let d = (try? SubscriptionHWID.loadOrCreateDeviceId(paths: p)) ?? Data()
            lock.lock(); results[i] = d; lock.unlock()
        }
        XCTAssertEqual(Set(results).count, 1, "every concurrent caller must see the same key")
        XCTAssertEqual(results[0].count, 32)
        let onDisk = try Data(contentsOf: URL(fileURLWithPath: p.deviceIdPath))
        XCTAssertEqual(onDisk, results[0])
        let attrs = try FileManager.default.attributesOfItem(atPath: p.deviceIdPath)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
    }

    func testCorruptDeviceIdIsReplacedOnce() throws {
        try FileManager.default.createDirectory(
            atPath: (paths.deviceIdPath as NSString).deletingLastPathComponent, withIntermediateDirectories: true
        )
        try Data("short".utf8).write(to: URL(fileURLWithPath: paths.deviceIdPath))
        let a = try SubscriptionHWID.loadOrCreateDeviceId(paths: paths)
        let b = try SubscriptionHWID.loadOrCreateDeviceId(paths: paths)
        XCTAssertEqual(a.count, 32)
        XCTAssertEqual(a, b)
    }

    func testCreateExclusiveNeverOverwrites() throws {
        let path = tmpDir.appendingPathComponent("once").path
        XCTAssertTrue(try AtomicFile.createExclusive(Data("first".utf8), at: path))
        XCTAssertFalse(try AtomicFile.createExclusive(Data("second".utf8), at: path))
        XCTAssertEqual(try String(contentsOfFile: path, encoding: .utf8), "first")
        let leftovers = try FileManager.default.contentsOfDirectory(atPath: tmpDir.path).filter { $0.contains(".excl_") }
        XCTAssertTrue(leftovers.isEmpty)
    }

    // MARK: - Hysteria 2 multi-port authority

    func testHysteria2PortRangeInAuthority() throws {
        let p = RecordingProber(body: "")
        let onlyRange = try Hysteria2URIParser.parse("hysteria2://auth@203.0.113.77:20000-20500/?sni=hy2.example.com#R", prober: p)
        XCTAssertEqual(onlyRange["port"]?.intValue, 20000)
        XCTAssertEqual(onlyRange["portRange"]?.stringValue, "20000-20500")

        let mixed = try Hysteria2URIParser.parse("hy2://auth@203.0.113.77:443,20000-20500?sni=hy2.example.com#M", prober: p)
        XCTAssertEqual(mixed["port"]?.intValue, 443)
        XCTAssertEqual(mixed["portRange"]?.stringValue, "20000-20500")
        let udp = mixed["xrayConfig"]?["outbounds"]?.arrayValue?.first?["streamSettings"]?["finalmask"]?["udp"]?.arrayValue ?? []
        XCTAssertEqual(udp.first?["settings"]?["remotePorts"]?.stringValue, "20000-20500")

        let v6 = try Hysteria2URIParser.parse("hy2://auth@[2001:db8::1]:20000-20100?sni=hy2.example.com#V6", prober: p)
        XCTAssertEqual(v6["portRange"]?.stringValue, "20000-20100")

        // Same range twice is fine, conflicting ranges, two ranges and too-wide ranges are rejected.
        XCTAssertNoThrow(try Hysteria2URIParser.parse("hy2://auth@203.0.113.77:443,20000-20500?mport=20000-20500", prober: p))
        XCTAssertThrowsError(try Hysteria2URIParser.parse("hy2://auth@203.0.113.77:443,20000-20500?mport=30000-30500", prober: p))
        XCTAssertThrowsError(try Hysteria2URIParser.parse("hy2://auth@203.0.113.77:1000-2000,3000-4000", prober: p))
        XCTAssertThrowsError(try Hysteria2URIParser.parse("hy2://auth@203.0.113.77:1000-50000", prober: p))
        XCTAssertThrowsError(try Hysteria2URIParser.parse("hy2://auth@203.0.113.77:443,444", prober: p))
        // Garbage ranges never reach PF: inverted, empty, full-span, out of bounds — in the authority and in mport.
        for bad in ["30000-20000", "20000-20000", "1-65535", "0-100", "65000-65536", "443,30000-20000", "20000-", "-20000"] {
            XCTAssertThrowsError(try Hysteria2URIParser.parse("hy2://auth@203.0.113.77:\(bad)?sni=hy2.example.com", prober: p), bad)
        }
        for bad in ["30000-20000", "1-65535", "0-100", "abc"] {
            XCTAssertThrowsError(try Hysteria2URIParser.parse("hy2://auth@203.0.113.77:443?mport=\(bad)&sni=hy2.example.com", prober: p), bad)
        }
    }

    // MARK: - Orphan lifecycle

    private func importSub(_ body: String, prober: RecordingProber) throws -> String {
        prober.body = body
        let imp = SubscriptionCommands.importSubscription(
            rawInput: #"{"url":"https://panel.example.com/sub/xyz"}"#, paths: paths, prober: prober
        )
        XCTAssertFalse(imp.isError, "\(imp.payload)")
        return try XCTUnwrap(imp.payload["subscriptionId"]?.stringValue)
    }

    private func refresh(_ subId: String, _ body: String, prober: RecordingProber) {
        prober.body = body
        let out = SubscriptionCommands.refreshSubscription(
            rawInput: #"{"id":"\#(subId)"}"#, background: true, paths: paths, prober: prober
        )
        XCTAssertFalse(out.isError, "\(out.payload)")
    }

    private func servers() throws -> [[String: JSONValue]] {
        (try ServerStore.load(paths: paths)["servers"]?.arrayValue ?? []).compactMap { $0.objectValue }
    }

    private func setActive(_ id: String) throws {
        var store = try ServerStore.load(paths: paths)
        store["activeId"] = .string(id)
        try ServerStore.save(store, paths: paths)
    }

    func testSubscriptionDuringFailoverPreservesPreferredUntilExplicitDeletion() throws {
        let prober = RecordingProber(body: "")
        let subId = try importSub("\(alpha)\n\(beta)", prober: prober)
        let all = try servers()
        let primary = try XCTUnwrap(all.first { $0["name"]?.stringValue == "Alpha" }?["id"])
        let backup = try XCTUnwrap(all.first { $0["name"]?.stringValue == "Beta" }?["id"])
        var store = try ServerStore.load(paths: paths)
        store["activeId"] = backup
        store["preferredId"] = primary
        try ServerStore.save(store, paths: paths)

        refresh(subId, beta, prober: prober)
        XCTAssertEqual(try servers().first { $0["id"] == primary }?["orphaned"], .bool(true))
        XCTAssertEqual(try ServerStore.load(paths: paths)["preferredId"], primary)

        let result = SubscriptionCommands.deleteSubscription(rawInput: #"{"id":"\#(subId)"}"#, paths: paths)
        XCTAssertFalse(result.isError)
        let remaining = try ServerStore.load(paths: paths)
        XCTAssertNil(remaining["preferredId"])
        XCTAssertEqual(remaining["activeId"], backup)
        XCTAssertEqual(try servers().compactMap { $0["id"] }, [backup])
    }

    func testOrphanIsReadoptedWhenItReturns() throws {
        let prober = RecordingProber(body: "")
        let subId = try importSub("\(alpha)\n\(beta)", prober: prober)
        let alphaId = try XCTUnwrap(try servers().first { $0["name"]?.stringValue == "Alpha" }?["id"]?.stringValue)
        try setActive(alphaId)

        refresh(subId, beta, prober: prober)
        var a = try XCTUnwrap(try servers().first { $0["id"]?.stringValue == alphaId })
        XCTAssertEqual(a["orphaned"]?.boolValue, true)
        XCTAssertNil(a["subscriptionId"])
        XCTAssertEqual(a[SubscriptionCommands.orphanedFromKey]?.stringValue, subId)

        refresh(subId, "\(alpha)\n\(beta)", prober: prober)
        XCTAssertEqual(try servers().count, 2, "a returning server must not be duplicated next to its orphan")
        a = try XCTUnwrap(try servers().first { $0["id"]?.stringValue == alphaId })
        XCTAssertNil(a["orphaned"])
        XCTAssertNil(a[SubscriptionCommands.orphanedFromKey])
        XCTAssertEqual(a["subscriptionId"]?.stringValue, subId)
    }

    func testOrphanIsRemovedOnceItStopsProtectingASession() throws {
        let prober = RecordingProber(body: "")
        let subId = try importSub("\(alpha)\n\(beta)", prober: prober)
        let all = try servers()
        let alphaId = try XCTUnwrap(all.first { $0["name"]?.stringValue == "Alpha" }?["id"]?.stringValue)
        let betaId = try XCTUnwrap(all.first { $0["name"]?.stringValue == "Beta" }?["id"]?.stringValue)
        try setActive(alphaId)
        refresh(subId, beta, prober: prober)
        XCTAssertEqual(try servers().count, 2)

        try setActive(betaId)
        refresh(subId, beta, prober: prober)
        XCTAssertEqual(try servers().map { $0["id"]?.stringValue }, [betaId])
    }

    func testDeletingSubscriptionClearsOrphanFlag() throws {
        let prober = RecordingProber(body: "")
        let subId = try importSub("\(alpha)\n\(beta)", prober: prober)
        let alphaId = try XCTUnwrap(try servers().first { $0["name"]?.stringValue == "Alpha" }?["id"]?.stringValue)
        try setActive(alphaId)
        refresh(subId, beta, prober: prober)

        let del = SubscriptionCommands.deleteSubscription(rawInput: #"{"id":"\#(subId)"}"#, paths: paths)
        XCTAssertFalse(del.isError)
        let kept = try XCTUnwrap(try servers().first { $0["id"]?.stringValue == alphaId })
        XCTAssertNil(kept["orphaned"])
        XCTAssertNil(kept[SubscriptionCommands.orphanedFromKey])
        XCTAssertEqual(try ServerCommands.listServers(paths: paths).first?["orphaned"]?.boolValue, false)
    }

    // MARK: - Anti-DPI (finalmask)

    private let fragment: JSONValue = .object(["packets": .string("tlshello"), "length": .string("100-200"), "interval": .string("10-20")])
    private let noise: JSONValue = .object(["rand": .string("10-20"), "delay": .string("10-16")])

    func testAntiDpiApplicabilityFollowsTransport() throws {
        let p = RecordingProber(body: "")
        let vless = try VlessURIParser.parse(alpha, prober: p)
        let reality = try VlessURIParser.parse(
            "vless://11111111-1111-4111-8111-111111111111@203.0.113.10:443?security=reality&sni=example.com&pbk=AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA&sid=ab&fp=chrome#R",
            prober: p
        )
        let hy2 = try Hysteria2URIParser.parse("hy2://auth@203.0.113.77:443?sni=hy2.example.com&obfs=salamander&obfs-password=x&mport=20000-20500", prober: p)
        XCTAssertEqual(AntiDPI.applicability(of: vless), .tcp)
        XCTAssertEqual(AntiDPI.applicability(of: hy2), .udp)
        XCTAssertTrue(AntiDPI.info(for: reality).reality)
        XCTAssertFalse(AntiDPI.info(for: vless).reality)

        XCTAssertThrowsError(try AntiDPI.validatedOverride(.object(["udpNoise": noise]), for: vless))
        XCTAssertThrowsError(try AntiDPI.validatedOverride(.object(["tlsFragment": fragment]), for: hy2))
        XCTAssertThrowsError(try AntiDPI.validatedOverride(.object(["bogus": .null]), for: vless))
        XCTAssertThrowsError(try AntiDPI.validatedOverride(
            .object(["tlsFragment": .object(["packets": .string("tlshello"), "length": .string("99999"), "interval": .string("1")])]),
            for: vless
        ))

        // Noise lands after salamander and before udphop.
        var hyCfg = try XCTUnwrap(hy2["xrayConfig"]?.objectValue)
        try AntiDPI.apply(["udpNoise": noise], to: &hyCfg)
        let types = (hyCfg["outbounds"]?.arrayValue?.first?["streamSettings"]?["finalmask"]?["udp"]?.arrayValue ?? [])
            .compactMap { $0["type"]?.stringValue }
        XCTAssertEqual(types, ["salamander", "noise", "udphop"])

        // Set then clear a fragment; finalmask disappears entirely when empty.
        var cfg = try XCTUnwrap(vless["xrayConfig"]?.objectValue)
        try AntiDPI.apply(["tlsFragment": fragment], to: &cfg)
        XCTAssertEqual(AntiDPI.info(for: vless.merging(["xrayConfig": .object(cfg)]) { $1 }).tlsFragment, .recommended)
        try AntiDPI.apply(["tlsFragment": .null], to: &cfg)
        XCTAssertNil(cfg["outbounds"]?.arrayValue?.first?["streamSettings"]?["finalmask"])

        if FileManager.default.isExecutableFile(atPath: "/usr/local/libexec/nukero-xray") {
            try AntiDPI.apply(["tlsFragment": fragment], to: &cfg)
            XCTAssertTrue(XrayConfigBuilder.validateConfig(cfg).ok)
            XCTAssertTrue(XrayConfigBuilder.validateConfig(hyCfg).ok)
        }
    }

    func testSetAntiDpiPersistsAndSurvivesSubscriptionRefresh() throws {
        let prober = RecordingProber(body: "")
        let subId = try importSub("\(alpha)\n\(beta)", prober: prober)
        let alphaId = try XCTUnwrap(try servers().first { $0["name"]?.stringValue == "Alpha" }?["id"]?.stringValue)
        let betaId = try XCTUnwrap(try servers().first { $0["name"]?.stringValue == "Beta" }?["id"]?.stringValue)
        try setActive(betaId) // Alpha is not live: no daemon reconnect in a unit test
        prober.reachableBySuffix = ["antidpi-candidate": true, "antidpi-baseline": true]

        let req = JSONValue.object(["id": .string(alphaId), "antiDpi": .object(["tlsFragment": fragment])])
        let out = ServerCommands.updateServer(
            rawJSON: String(decoding: try req.encodeData(pretty: false, sortedKeys: true), as: UTF8.self),
            paths: paths, runner: AcceptAllRunner(), prober: prober
        )
        XCTAssertFalse(out.isError, "\(out.payload)")
        XCTAssertEqual(out.payload["activated"]?.boolValue, false)
        let listed = try ServerCommands.listServers(paths: paths).first { $0["id"]?.stringValue == alphaId }
        XCTAssertEqual(listed?["antiDpi"]?["tlsFragment"]?["packets"]?.stringValue, "tlshello")

        // Provider changes SNI: the user's fragment must be re-applied, not dropped.
        let changed = alpha.replacingOccurrences(of: "sni=a.example.com", with: "sni=z.example.com")
        refresh(subId, "\(changed)\n\(beta)", prober: prober)
        let refreshed = try XCTUnwrap(try servers().first { $0["id"]?.stringValue == alphaId })
        XCTAssertEqual(AntiDPI.info(for: refreshed).tlsFragment, .recommended)
        XCTAssertEqual(refreshed["sni"]?.stringValue, "z.example.com")
    }

    // MARK: - Anti-DPI connectivity preflight (review point 4)

    private func setAntiDpi(_ id: String, _ antiDpi: [String: JSONValue], force: Bool = false, prober: RecordingProber) throws -> ServerCommands.CommandOutput {
        var obj: [String: JSONValue] = ["id": .string(id), "antiDpi": .object(antiDpi)]
        if force { obj["force"] = .bool(true) }
        return ServerCommands.updateServer(
            rawJSON: String(decoding: try JSONValue.object(obj).encodeData(pretty: false, sortedKeys: true), as: UTF8.self),
            paths: paths, runner: AcceptAllRunner(), prober: prober
        )
    }

    private func twoServers(_ prober: RecordingProber) throws -> (alpha: String, beta: String) {
        _ = try importSub("\(alpha)\n\(beta)", prober: prober)
        let a = try XCTUnwrap(try servers().first { $0["name"]?.stringValue == "Alpha" }?["id"]?.stringValue)
        let b = try XCTUnwrap(try servers().first { $0["name"]?.stringValue == "Beta" }?["id"]?.stringValue)
        try setActive(b)
        return (a, b)
    }

    func testPreflightVerdictTable() {
        func r(_ ok: Bool) -> ProbeServerResult {
            ProbeServerResult(id: "x", name: "", host: "", ip: nil, port: 443, latencyMs: nil, reachable: ok, error: ok ? nil : "timeout")
        }
        XCTAssertEqual(ServerCommands.antiDPIPreflightVerdict(candidate: r(true), baseline: r(false)), .passed,
                       "masks that unblock a censored server must be accepted")
        XCTAssertEqual(ServerCommands.antiDPIPreflightVerdict(candidate: r(true), baseline: r(true)), .passed)
        guard case .rejected = ServerCommands.antiDPIPreflightVerdict(candidate: r(false), baseline: r(true)) else {
            return XCTFail("server answers without the masks but not with them: must reject")
        }
        guard case .unverified = ServerCommands.antiDPIPreflightVerdict(candidate: r(false), baseline: r(false)) else {
            return XCTFail("nothing gets through: unverified")
        }
        guard case .unverified = ServerCommands.antiDPIPreflightVerdict(candidate: nil, baseline: nil) else {
            return XCTFail("no probe results: unverified, never silently passed")
        }
    }

    func testMaskTheServerDropsIsRejectedAndNothingIsSaved() throws {
        let prober = RecordingProber(body: "")
        let ids = try twoServers(prober)
        prober.reachableBySuffix = ["antidpi-candidate": false, "antidpi-baseline": true]
        let before = try servers().first { $0["id"]?.stringValue == ids.alpha }

        let out = try setAntiDpi(ids.alpha, ["tlsFragment": fragment], prober: prober)
        XCTAssertTrue(out.isError)
        XCTAssertTrue("\(out.payload)".contains("does not answer with these anti-DPI settings"), "\(out.payload)")
        XCTAssertEqual(try servers().first { $0["id"]?.stringValue == ids.alpha }, before)

        // Both probes ran in the same batch, as ephemeral Xray outbounds; only the candidate carries the mask.
        let batch = try XCTUnwrap(prober.pingedBatches.last)
        let cand = try XCTUnwrap(batch.first { $0["id"]?.stringValue?.hasSuffix("antidpi-candidate") == true })
        let base = try XCTUnwrap(batch.first { $0["id"]?.stringValue?.hasSuffix("antidpi-baseline") == true })
        XCTAssertNil(cand["useLocalProxyPort"]); XCTAssertNil(base["useLocalProxyPort"])
        XCTAssertEqual(cand["xrayProbeOutbounds"]?.arrayValue?.first?["streamSettings"]?["finalmask"]?["tcp"]?.arrayValue?.first?["type"]?.stringValue, "fragment")
        XCTAssertNil(base["xrayProbeOutbounds"]?.arrayValue?.first?["streamSettings"]?["finalmask"])
    }

    func testUnverifiableChangeNeedsExplicitForce() throws {
        let prober = RecordingProber(body: "")
        let ids = try twoServers(prober)
        prober.reachableBySuffix = [:] // offline: no results at all

        let out = try setAntiDpi(ids.alpha, ["tlsFragment": fragment], prober: prober)
        XCTAssertFalse(out.isError)
        XCTAssertEqual(out.payload["status"]?.stringValue, "unverified")
        XCTAssertNotNil(out.payload["reason"]?.stringValue)
        XCTAssertNil(AntiDPI.info(for: try XCTUnwrap(try servers().first { $0["id"]?.stringValue == ids.alpha })).tlsFragment)

        let pings = prober.pingedBatches.count
        let forced = try setAntiDpi(ids.alpha, ["tlsFragment": fragment], force: true, prober: prober)
        XCTAssertEqual(forced.payload["status"]?.stringValue, "ok", "\(forced.payload)")
        XCTAssertEqual(prober.pingedBatches.count, pings, "force skips the probe")
        XCTAssertEqual(AntiDPI.info(for: try XCTUnwrap(try servers().first { $0["id"]?.stringValue == ids.alpha })).tlsFragment, .recommended)

        // The way back is never gated: turning the mask off works offline, without probing.
        let off = try setAntiDpi(ids.alpha, ["tlsFragment": .null], prober: prober)
        XCTAssertEqual(off.payload["status"]?.stringValue, "ok", "\(off.payload)")
        XCTAssertEqual(prober.pingedBatches.count, pings)
        XCTAssertNil(AntiDPI.info(for: try XCTUnwrap(try servers().first { $0["id"]?.stringValue == ids.alpha })).tlsFragment)
    }

    func testForceMustBeABoolean() throws {
        let prober = RecordingProber(body: "")
        let ids = try twoServers(prober)
        let raw = #"{"id":"\#(ids.alpha)","antiDpi":{"tlsFragment":null},"force":"yes"}"#
        let out = ServerCommands.updateServer(rawJSON: raw, paths: paths, runner: AcceptAllRunner(), prober: prober)
        XCTAssertTrue(out.isError, "a non-boolean force must not be read as an anti-DPI request")
    }

    /// Probes must test what the daemon runs: in a chain the exit's mask is dropped and its
    /// TLS Fragment moves to `relay-entry` (`buildChainedConfig`), so the probe outbounds must too.
    func testChainProbeOutboundsMirrorTheRuntimeConfig() throws {
        let p = RecordingProber(body: "")
        var exit = try VlessURIParser.parse(alpha.replacingOccurrences(of: "#Alpha", with: "&fragment=tlshello,100-200,10-20#Alpha"), prober: p)
        let relay = try VlessURIParser.parse(beta, prober: p)
        exit["relayServerId"] = relay["id"]
        let outs = XrayConfigBuilder.extractProbeOutbounds(server: exit, egressServer: relay)
        XCTAssertEqual(outs.count, 2)
        XCTAssertNil(outs[0]["streamSettings"]?["finalmask"])
        XCTAssertEqual(outs[1]["tag"]?.stringValue, XrayConfigBuilder.relayEntryTag)
        XCTAssertEqual(outs[1]["streamSettings"]?["finalmask"]?["tcp"]?.arrayValue?.first?["type"]?.stringValue, "fragment")
    }

    func testChainedConfigKeepsFinalmaskOnlyOnTheVisibleHop() throws {
        let p = RecordingProber(body: "")
        let exit = try VlessURIParser.parse(alpha.replacingOccurrences(of: "#Alpha", with: "&fragment=tlshello,100-200,10-20#Alpha"), prober: p)
        let relay = try VlessURIParser.parse(beta, prober: p)
        let chained = try XrayConfigBuilder.buildChainedConfig(
            exitConfig: try XCTUnwrap(exit["xrayConfig"]?.objectValue),
            relayConfig: try XCTUnwrap(relay["xrayConfig"]?.objectValue)
        )
        let outs = chained["outbounds"]?.arrayValue ?? []
        let exitOut = try XCTUnwrap(outs.first { $0["tag"]?.stringValue == "proxy" })
        let relayOut = try XCTUnwrap(outs.first { $0["tag"]?.stringValue == XrayConfigBuilder.relayEntryTag })
        XCTAssertNil(exitOut["streamSettings"]?["finalmask"], "exit handshake is inside the relay tunnel")
        XCTAssertEqual(relayOut["streamSettings"]?["finalmask"]?["tcp"]?.arrayValue?.first?["type"]?.stringValue, "fragment")
    }

    /// Contract (ADR 0008): `finalmask` is written only by the share-link/Hy2 parsers, the config builder
    /// and `AntiDPI`, and only ever onto a proxy outbound's `streamSettings`, never `freedom`/`direct`.
    func testFinalmaskIsOnlyWrittenByAllowedModules() throws {
        let src = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Sources")
        let allowed: Set<String> = ["AntiDPI.swift", "ShareLink.swift", "Hysteria2URIParser.swift", "XrayConfigBuilder.swift"]
        var offenders: [String] = []
        let files = FileManager.default.enumerator(at: src, includingPropertiesForKeys: nil)
        while let url = files?.nextObject() as? URL {
            guard url.pathExtension == "swift" else { continue }
            let text = try String(contentsOf: url, encoding: .utf8)
            if text.contains("[\"finalmask\"] =") && !allowed.contains(url.lastPathComponent) {
                offenders.append(url.lastPathComponent)
            }
        }
        XCTAssertEqual(offenders, [], "finalmask written outside the allowed modules")

        let p = RecordingProber(body: "")
        let profiles = [
            try VlessURIParser.parse(alpha.replacingOccurrences(of: "#Alpha", with: "&fragment=tlshello,100-200,10-20#Alpha"), prober: p),
            try Hysteria2URIParser.parse("hy2://auth@203.0.113.77:443,20000-20500?obfs=salamander&obfs-password=x", prober: p),
        ]
        for profile in profiles {
            for out in profile["xrayConfig"]?["outbounds"]?.arrayValue ?? [] {
                let proto = (out["protocol"]?.stringValue ?? "").lowercased()
                if ["freedom", "direct", "blackhole"].contains(proto) {
                    XCTAssertNil(out["streamSettings"]?["finalmask"])
                }
                XCTAssertFalse(["freedom", "direct"].contains(proto))
            }
        }
    }

    // MARK: - IP rule reachability

    func testIneffectiveIPRulesAreReportedOncePerSource() throws {
        XCTAssertEqual(IPRuleReachability.ineffectiveReason(cidr: "192.168.1.0/24", action: "proxy"), .privateNetwork)
        XCTAssertEqual(IPRuleReachability.ineffectiveReason(cidr: "10.1.2.3", action: "block"), .privateNetwork)
        XCTAssertNil(IPRuleReachability.ineffectiveReason(cidr: "192.168.1.0/24", action: "direct"))
        XCTAssertEqual(IPRuleReachability.ineffectiveReason(cidr: "203.0.113.5/32", action: "proxy", relayIPs: ["203.0.113.5"]), .serverAddress)
        XCTAssertNil(IPRuleReachability.ineffectiveReason(cidr: "0.0.0.0/0", action: "proxy"))
        XCTAssertNil(IPRuleReachability.ineffectiveReason(cidr: "203.0.113.0/24", action: "proxy"))
        XCTAssertEqual(IPRuleReachability.ineffectiveReason(cidr: "169.254.1.1", action: "proxy"), .linkLocal)

        let compiled = try IPRules.compile(rawRules: [
            ["cidr": .string("192.168.0.0/16"), "action": .string("direct")],
            ["cidr": .string("10.0.0.0/8"), "action": .string("proxy")],
        ])
        XCTAssertNil(compiled.first { $0.cidr == "192.168.0.0/16" }?.warning)
        XCTAssertEqual(compiled.first { $0.cidr == "10.0.0.0/8" }?.warning, "not tunnelled: privateNetwork")
    }
}
