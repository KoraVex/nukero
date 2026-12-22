import NukeroSchema
import XCTest
@testable import NetWatchCore

/// A system with servers, a virtual clock and a tunnel that answers only through healthy servers.
private final class FakeFailoverHost: FailoverHost {
    struct Server {
        var engine: String
        var latencyMs: Int?
        /// Answers a direct reachability check (`server ping`).
        var reachable: Bool
        /// Carries traffic once active (the tunnel probe through 18089 succeeds).
        var carriesTraffic: Bool
        /// `server activate` succeeds for it.
        var activates = true
    }

    var now = Date(timeIntervalSince1970: 1_000_000)
    var isCLIExecutable = true
    var isDesiredStateOn = true
    var hasPauseState = false
    var isCaptivePauseActive = false
    var isFailoverEnabled = true
    var isFailbackEnabled = true
    var failoverSettingsGeneration = 0
    var failoverBackupOrder: [String]?
    var failoverExcludedServers: [String] = []
    var hasPrimaryNetwork = true
    var running: Set<String> = ["com.nukero.xray", "com.nukero.awg", "com.nukero.singbox"]

    var servers: [String: Server]
    var order: [String]
    var active: String
    var preferred: String
    var syncPFChangesIPs = false
    /// Runs after `server ping` (simulates someone else switching meanwhile).
    var onPing: (() -> Void)?
    /// Runs when `server activate` is requested, after netwatch's own re-check and before the CLI takes the
    /// state lock (simulates a change in that last window).
    var onActivateRequest: (() -> Void)?
    /// Seconds one probe takes (a failing probe waits for its timeout).
    var probeDuration: TimeInterval = 1

    private(set) var actions: [String] = []
    private(set) var probes = 0
    private(set) var published: [[String: Any]] = []
    private(set) var logs: [String] = []

    init(servers: [(String, Server)], active: String) {
        self.servers = Dictionary(uniqueKeysWithValues: servers)
        self.order = servers.map(\.0)
        self.active = active
        self.preferred = active
    }

    var activeServerMetadata: Data? {
        try? JSONSerialization.data(withJSONObject: [
            "activeServerId": active,
            "preferredServerId": preferred,
            "serverCount": servers.count,
            "engine": servers[active]?.engine ?? "xray",
        ])
    }

    func isDaemonRunning(_ label: String) -> Bool { running.contains(label) }
    func kickstart(_ label: String) {
        actions.append("kickstart \(label)")
        running.insert(label)
    }
    func runCLI(_ args: [String], timeout: TimeInterval) { actions.append("cli \(args.joined(separator: " "))") }
    func log(_ message: String) { logs.append(message) }
    func sleep(_ seconds: TimeInterval) { now = now.addingTimeInterval(seconds) }

    func probeTunnel() -> TunnelProbeResult {
        probes += 1
        let ok = servers[active]?.carriesTraffic == true && running.isSuperset(of: activeDaemons)
        now = now.addingTimeInterval(ok ? 0.2 : probeDuration)
        return TunnelProbeResult(ok: ok, latencyMs: ok ? 120 : nil)
    }

    private var activeDaemons: Set<String> {
        [servers[active]?.engine == "awg" ? "com.nukero.awg" : "com.nukero.xray", "com.nukero.singbox"]
    }

    func runCLICapturing(_ args: [String], stdin: Data?, timeout: TimeInterval) -> CLIResult {
        switch args {
        case ["server", "sync-pf"]:
            actions.append("sync-pf")
            if syncPFChangesIPs, var server = servers[active] {
                server.carriesTraffic = true
                servers[active] = server
            }
            let body = ["status": "ok", "ipsChanged": syncPFChangesIPs, "engineRestarted": false] as [String: Any]
            return CLIResult(status: 0, stdout: try! JSONSerialization.data(withJSONObject: body))
        case ["server", "ping", "--json"]:
            actions.append("ping")
            let list = order.map { id -> [String: Any] in
                let s = servers[id]!
                return ["id": id, "reachable": s.reachable, "latencyMs": s.latencyMs as Any, "engine": s.engine]
            }
            onPing?()
            return CLIResult(status: 0, stdout: try! JSONSerialization.data(withJSONObject: list))
        case ["server", "activate", "--stdin"]:
            let request = try! JSONSerialization.jsonObject(with: stdin!) as! [String: Any]
            let id = request["id"] as! String, origin = request["origin"] as! String
            onActivateRequest?()
            // The CLI compares the expectation with its own state under StateLock and changes nothing on mismatch.
            if let raw = request["expect"] {
                let expect = try! JSONDecoder().decode(ActivationExpectation.self,
                                                       from: JSONSerialization.data(withJSONObject: raw))
                let current = ActivationExpectation(
                    activeServerId: active, preferredServerId: preferred, desiredStateOn: isDesiredStateOn,
                    captivePauseActive: isCaptivePauseActive, failoverEnabled: isFailoverEnabled,
                    settingsGeneration: failoverSettingsGeneration)
                if let field = expect.mismatch(with: current) {
                    actions.append("stale \(id) \(field)")
                    return CLIResult(status: 3, stdout: Data("{\"status\":\"stale\"}".utf8))
                }
            }
            actions.append("activate \(id) \(origin)")
            now = now.addingTimeInterval(5)
            guard servers[id]?.activates == true else { return CLIResult(status: 1, stdout: Data()) }
            active = id
            if origin == "user" { preferred = id }
            return CLIResult(status: 0, stdout: Data("{}".utf8))
        default:
            XCTFail("unexpected CLI call \(args)")
            return CLIResult(status: 1, stdout: Data())
        }
    }

    func publishFailoverState(_ data: Data) {
        published.append(try! JSONSerialization.jsonObject(with: data) as! [String: Any])
    }

    var switches: [String] { actions.filter { $0.hasPrefix("activate") } }
}

private func awgAndXray(awgCarries: Bool = false, xrayCarries: Bool = true) -> FakeFailoverHost {
    FakeFailoverHost(servers: [
        ("awg-de", .init(engine: "awg", latencyMs: nil, reachable: false, carriesTraffic: awgCarries)),
        ("xray-de", .init(engine: "xray", latencyMs: 90, reachable: true, carriesTraffic: xrayCarries)),
    ], active: "awg-de")
}

/// Runs ticks the way the daemon's timer does, until `until` returns true or `limit` passes.
@discardableResult
private func runTicks(_ failover: NetWatchFailover, _ host: FakeFailoverHost, for seconds: TimeInterval,
                      until: (() -> Bool)? = nil) -> Int {
    let end = host.now.addingTimeInterval(seconds)
    var ticks = 0
    while host.now < end {
        let delay = failover.tick()
        ticks += 1
        if until?() == true { break }
        host.sleep(delay)
    }
    return ticks
}

final class FailoverMonitorTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 2_000_000)
    private let context = FailoverContext(enabled: true, protectionWanted: true, hasNetwork: true,
                                          activeServerId: "a", preferredServerId: "a", serverCount: 2, engine: "awg")

    private func fail(_ monitor: inout FailoverMonitor, at offset: TimeInterval, context: FailoverContext? = nil) -> FailoverDecision {
        monitor.record(probeOk: false, latencyMs: nil, startedAt: t0.addingTimeInterval(offset),
                       now: t0.addingTimeInterval(offset + 1), context: context ?? self.context)
    }

    func testOutageNeedsBothEnoughFailuresAndTheWindow() {
        var monitor = FailoverMonitor()
        XCTAssertEqual(fail(&monitor, at: 0), .none)
        XCTAssertEqual(fail(&monitor, at: 2), .none)
        XCTAssertEqual(fail(&monitor, at: 4), .none, "three failures within 5 s are not an outage yet")
        XCTAssertEqual(monitor.phase, .degraded)
        XCTAssertEqual(fail(&monitor, at: 14), .repairThenFailover)
    }

    func testOneSuccessResetsTheOutage() {
        var monitor = FailoverMonitor()
        _ = fail(&monitor, at: 0)
        _ = fail(&monitor, at: 5)
        _ = monitor.record(probeOk: true, latencyMs: 80, startedAt: t0.addingTimeInterval(10),
                           now: t0.addingTimeInterval(10.2), context: context)
        XCTAssertEqual(monitor.phase, .healthy)
        XCTAssertEqual(monitor.consecutiveFailures, 0)
        XCTAssertEqual(fail(&monitor, at: 20), .none)
    }

    func testNetworkChangeRestartsTheOutageClock() {
        var monitor = FailoverMonitor()
        _ = fail(&monitor, at: 0)
        _ = fail(&monitor, at: 5)
        monitor.networkChanged(now: t0)
        XCTAssertEqual(fail(&monitor, at: 10), .none)
        XCTAssertEqual(fail(&monitor, at: 15), .none)
        XCTAssertEqual(fail(&monitor, at: 20), .none, "only 10 s of failures on the new network")
        XCTAssertEqual(fail(&monitor, at: 25), .repairThenFailover)
    }

    func testNoNetworkNeverFailsOver() {
        var monitor = FailoverMonitor()
        var offline = context
        offline.hasNetwork = false
        for i in 0..<10 {
            XCTAssertEqual(fail(&monitor, at: TimeInterval(i * 5), context: offline), .none)
        }
        XCTAssertEqual(monitor.phase, .idle)
    }

    func testDisabledOrPausedSuspends() {
        for change in [{ (c: inout FailoverContext) in c.enabled = false },
                       { (c: inout FailoverContext) in c.protectionWanted = false }] {
            var monitor = FailoverMonitor()
            var ctx = context
            change(&ctx)
            for i in 0..<10 {
                XCTAssertEqual(fail(&monitor, at: TimeInterval(i * 5), context: ctx), .none)
            }
            XCTAssertEqual(monitor.phase, .idle)
            XCTAssertEqual(monitor.consecutiveFailures, 0)
        }
    }

    func testCooldownEscalatesAndHoldsTheLastStep() {
        var monitor = FailoverMonitor()
        var expected: [TimeInterval] = []
        var now = t0
        for _ in 0..<4 {
            monitor.failoverFinished(to: nil, from: "a", now: now)
            expected.append(monitor.cooldownUntil!.timeIntervalSince(now))
            now = monitor.cooldownUntil!.addingTimeInterval(1)
        }
        XCTAssertEqual(expected, [60, 120, 300, 300])
        XCTAssertEqual(monitor.phase, .cooldown)
    }

    func testFailuresDuringCooldownDoNotRetrigger() {
        var monitor = FailoverMonitor()
        monitor.failoverFinished(to: nil, from: "a", now: t0)
        for offset in stride(from: 1.0, to: 59.0, by: 5.0) {
            XCTAssertEqual(fail(&monitor, at: offset), .none)
        }
        XCTAssertEqual(monitor.phase, .cooldown)
        XCTAssertEqual(fail(&monitor, at: 61), .repairThenFailover, "after the cooldown the outage is still on")
    }

    func testCandidatesPreferTheOtherEngineThenLatency() {
        let entries = [
            ServerPingEntry(id: "awg-nl", reachable: true, latencyMs: 20, engine: "awg"),
            ServerPingEntry(id: "xray-us", reachable: true, latencyMs: 180, engine: "xray"),
            ServerPingEntry(id: "xray-de", reachable: true, latencyMs: 60, engine: "xray"),
            ServerPingEntry(id: "xray-dead", reachable: false, latencyMs: nil, engine: "xray"),
            ServerPingEntry(id: "awg-de", reachable: true, latencyMs: 10, engine: "awg"),
        ]
        let ids = FailoverMonitor.candidates(entries, activeId: "awg-de", failedEngine: "awg").map(\.id)
        XCTAssertEqual(ids, ["xray-de", "xray-us", "awg-nl"])
        let excluding = FailoverMonitor.candidates(entries, activeId: "awg-de", failedEngine: "awg", excluding: ["xray-de"])
        XCTAssertEqual(excluding.map(\.id), ["xray-us", "awg-nl"])
    }

    private let orderEntries = [
        ServerPingEntry(id: "awg-nl", reachable: true, latencyMs: 20, engine: "awg"),
        ServerPingEntry(id: "xray-us", reachable: true, latencyMs: 180, engine: "xray"),
        ServerPingEntry(id: "xray-de", reachable: true, latencyMs: 60, engine: "xray"),
        ServerPingEntry(id: "xray-dead", reachable: false, latencyMs: nil, engine: "xray"),
        ServerPingEntry(id: "awg-fi", reachable: true, latencyMs: 30, engine: "awg"),
        ServerPingEntry(id: "awg-de", reachable: true, latencyMs: 10, engine: "awg"),
    ]

    func testCandidatesFollowTheOwnersOrder() {
        let ids = FailoverMonitor.candidates(orderEntries, activeId: "awg-de", failedEngine: "awg",
                                             order: ["awg-nl", "xray-us", "awg-fi", "xray-de"]).map(\.id)
        XCTAssertEqual(ids, ["awg-nl", "xray-us", "awg-fi", "xray-de"], "the owner's order beats the engine rule")
    }

    func testCandidatesAppendUnlistedServersByTheAutomaticRule() {
        // `xray-dead` is listed but unreachable, `ghost` is not a server, the active one is skipped.
        let ids = FailoverMonitor.candidates(orderEntries, activeId: "awg-de", failedEngine: "awg",
                                             order: ["ghost", "awg-fi", "xray-dead", "awg-de"]).map(\.id)
        XCTAssertEqual(ids, ["awg-fi", "xray-de", "xray-us", "awg-nl"])
    }

    func testCandidatesSkipExcludedServersEvenWhenOrdered() {
        let ids = FailoverMonitor.candidates(orderEntries, activeId: "awg-de", failedEngine: "awg",
                                             excluding: ["awg-fi", "xray-de"],
                                             order: ["awg-fi", "awg-nl"]).map(\.id)
        XCTAssertEqual(ids, ["awg-nl", "xray-us"])
    }

    func testCandidatesWithoutOrderKeepTheAutomaticRule() {
        let auto = FailoverMonitor.candidates(orderEntries, activeId: "awg-de", failedEngine: "awg").map(\.id)
        XCTAssertEqual(auto, ["xray-de", "xray-us", "awg-nl", "awg-fi"])
        XCTAssertEqual(FailoverMonitor.candidates(orderEntries, activeId: "awg-de", failedEngine: "awg", order: nil).map(\.id), auto)
        XCTAssertEqual(FailoverMonitor.candidates(orderEntries, activeId: "awg-de", failedEngine: "awg", order: []).map(\.id), auto)
    }

    func testFailbackWaitsDwellAndConfirmations() {
        var monitor = FailoverMonitor()
        var onFallback = context
        onFallback.activeServerId = "b"
        onFallback.preferredServerId = "a"
        monitor.failoverFinished(to: "b", from: "a", now: t0)
        func ok(_ offset: TimeInterval) -> FailoverDecision {
            monitor.record(probeOk: true, latencyMs: 90, startedAt: t0.addingTimeInterval(offset),
                           now: t0.addingTimeInterval(offset), context: onFallback)
        }
        XCTAssertEqual(ok(1), .none)
        XCTAssertEqual(ok(890), .none, "dwell on the fallback first")
        XCTAssertEqual(ok(902), .checkFailback(preferredId: "a"))
        XCTAssertFalse(monitor.failbackProbe(reachable: true, now: t0.addingTimeInterval(903)))
        XCTAssertEqual(ok(950), .none, "the confirming check waits")
        XCTAssertEqual(ok(1024), .checkFailback(preferredId: "a"))
        XCTAssertFalse(monitor.failbackProbe(reachable: true, now: t0.addingTimeInterval(1025)), "three confirmations")
        XCTAssertEqual(ok(1146), .checkFailback(preferredId: "a"))
        XCTAssertTrue(monitor.failbackProbe(reachable: true, now: t0.addingTimeInterval(1147)))
    }

    /// A fallback that just lost probes is not a stable base for switching back: the dwell restarts.
    func testFailedProbeOnTheFallbackRestartsTheDwell() {
        var monitor = FailoverMonitor()
        var onFallback = context
        onFallback.activeServerId = "b"
        onFallback.preferredServerId = "a"
        monitor.failoverFinished(to: "b", from: "a", now: t0)
        func record(_ ok: Bool, _ offset: TimeInterval) -> FailoverDecision {
            monitor.record(probeOk: ok, latencyMs: ok ? 90 : nil, startedAt: t0.addingTimeInterval(offset),
                           now: t0.addingTimeInterval(offset), context: onFallback)
        }
        XCTAssertEqual(record(true, 1), .none)
        XCTAssertEqual(record(true, 902), .checkFailback(preferredId: "a"))
        XCTAssertFalse(monitor.failbackProbe(reachable: true, now: t0.addingTimeInterval(903)))
        XCTAssertEqual(record(false, 1000), .none, "a hiccup on the fallback")
        XCTAssertEqual(record(true, 1030), .none)
        XCTAssertEqual(record(true, 1850), .none, "the dwell counts from the hiccup")
        XCTAssertEqual(record(true, 1901), .checkFailback(preferredId: "a"))
        XCTAssertFalse(monitor.failbackProbe(reachable: true, now: t0.addingTimeInterval(1902)),
                       "confirmations taken before the hiccup were dropped")
    }

    /// Confirmations taken on a network that is gone say nothing about the new one.
    func testNetworkChangeRestartsTheFailbackDwell() {
        var monitor = FailoverMonitor()
        var onFallback = context
        onFallback.activeServerId = "b"
        onFallback.preferredServerId = "a"
        monitor.failoverFinished(to: "b", from: "a", now: t0)
        XCTAssertEqual(monitor.record(probeOk: true, latencyMs: 90, startedAt: t0, now: t0, context: onFallback), .none)
        monitor.networkChanged(now: t0.addingTimeInterval(800))
        let t1000 = t0.addingTimeInterval(1000)
        XCTAssertEqual(monitor.record(probeOk: true, latencyMs: 90, startedAt: t1000, now: t1000, context: onFallback), .none)
        let t1701 = t0.addingTimeInterval(1701)
        XCTAssertEqual(monitor.record(probeOk: true, latencyMs: 90, startedAt: t1701, now: t1701, context: onFallback),
                       .checkFailback(preferredId: "a"))
    }

    func testFailbackOffKeepsTheFallback() {
        var monitor = FailoverMonitor()
        var onFallback = context
        onFallback.activeServerId = "b"
        onFallback.preferredServerId = "a"
        onFallback.failbackEnabled = false
        monitor.failoverFinished(to: "b", from: "a", now: t0)
        for offset in stride(from: 0.0, through: 7200, by: 45) {
            let at = t0.addingTimeInterval(offset)
            XCTAssertEqual(monitor.record(probeOk: true, latencyMs: 90, startedAt: at, now: at, context: onFallback), .none)
        }
        XCTAssertNil(monitor.nextFailbackAt)
    }

    func testFailedFailbackDoublesTheWaitAndFlappingKeepsIt() {
        var monitor = FailoverMonitor()
        monitor.failbackFinished(success: false, from: "b", to: "a", now: t0)
        XCTAssertEqual(monitor.nextFailbackAt, t0.addingTimeInterval(600))
        monitor.failbackFinished(success: false, from: "b", to: "a", now: t0)
        XCTAssertEqual(monitor.nextFailbackAt, t0.addingTimeInterval(1200))
        // A failback that dies within the stability window grows the wait too.
        monitor.failbackFinished(success: true, from: "b", to: "a", now: t0)
        monitor.failoverFinished(to: "b", from: "a", now: t0.addingTimeInterval(60))
        XCTAssertEqual(monitor.failbackBackoff, 2400)
    }

    func testStableFailbackResetsTheBackoff() {
        var monitor = FailoverMonitor()
        monitor.failbackFinished(success: false, from: "b", to: "a", now: t0)
        monitor.failbackFinished(success: true, from: "b", to: "a", now: t0)
        XCTAssertEqual(monitor.failbackBackoff, 600)
        _ = monitor.record(probeOk: true, latencyMs: 50, startedAt: t0.addingTimeInterval(901),
                           now: t0.addingTimeInterval(901), context: context)
        XCTAssertEqual(monitor.failbackBackoff, 300)
    }
}

final class NetWatchFailoverTests: XCTestCase {
    func testHealthyPublicationTracksSettingsAndHasBoundedStaleness() {
        let host = awgAndXray(awgCarries: true)
        let failover = NetWatchFailover(host: host)
        _ = failover.tick()
        host.sleep(10)
        _ = failover.tick()
        XCTAssertEqual(host.published.count, 1)
        host.failoverSettingsGeneration += 1
        host.isFailbackEnabled = false
        _ = failover.tick()
        XCTAssertEqual(host.published.count, 2)
        host.sleep(181)
        _ = failover.tick()
        XCTAssertEqual(host.published.count, 3)
        host.isCaptivePauseActive = true
        _ = failover.tick()
        host.isCaptivePauseActive = false
        _ = failover.tick()
        XCTAssertEqual(host.published.last?["phase"] as? String, "healthy")
    }

    func testHealthyStateRepublishedImmediatelyAfterOffOn() {
        let host = awgAndXray(awgCarries: true)
        let f = NetWatchFailover(host: host)
        for enabled in [true,false,true] {
            host.isDesiredStateOn = enabled
            _ = f.tick()
            XCTAssertEqual(host.published.last?["phase"] as? String, enabled ? "healthy" : "idle")
            host.sleep(10)
        }
    }

    func testDeadAmneziaWGFailsOverToXray() {
        let host = awgAndXray()
        host.probeDuration = 5
        let failover = NetWatchFailover(host: host)
        let start = host.now
        runTicks(failover, host, for: 120, until: { host.active == "xray-de" })
        XCTAssertEqual(host.switches, ["activate xray-de failover"])
        XCTAssertEqual(host.preferred, "awg-de", "an automatic switch never moves the preferred server")
        XCTAssertLessThan(host.now.timeIntervalSince(start), 40, "failover meets the simulated outage deadline")
        XCTAssertEqual(failover.monitor.lastSwitch?.reason, .failover)
        XCTAssertEqual(host.published.last?["phase"] as? String, "healthy")
        let last = host.published.last?["lastSwitch"] as? [String: Any]
        XCTAssertEqual(last?["toServerId"] as? String, "xray-de")
        XCTAssertTrue(host.actions.contains("sync-pf"), "repair runs before switching")
    }

    func testRepairThatFixesTheTunnelAvoidsASwitch() {
        let host = awgAndXray()
        host.syncPFChangesIPs = true
        let failover = NetWatchFailover(host: host)
        runTicks(failover, host, for: 90)
        XCTAssertEqual(host.switches, [])
        XCTAssertFalse(host.actions.contains("ping"))
        XCTAssertEqual(failover.monitor.phase, .healthy)
    }

    func testDeadEngineDaemonIsRestartedFirst() {
        let host = awgAndXray(awgCarries: true)
        host.running.remove("com.nukero.awg")
        let failover = NetWatchFailover(host: host)
        runTicks(failover, host, for: 90)
        XCTAssertTrue(host.actions.contains("kickstart com.nukero.awg"))
        XCTAssertEqual(host.switches, [])
    }

    func testTriesTheNextCandidateThenCoolsDown() {
        let host = FakeFailoverHost(servers: [
            ("awg-de", .init(engine: "awg", latencyMs: nil, reachable: false, carriesTraffic: false)),
            ("xray-de", .init(engine: "xray", latencyMs: 60, reachable: true, carriesTraffic: false)),
            ("xray-us", .init(engine: "xray", latencyMs: 150, reachable: true, carriesTraffic: false, activates: false)),
        ], active: "awg-de")
        let failover = NetWatchFailover(host: host)
        runTicks(failover, host, for: 60, until: { failover.monitor.phase == .cooldown })
        XCTAssertEqual(host.switches, ["activate xray-de failover", "activate xray-us failover"])
        XCTAssertEqual(failover.monitor.phase, .cooldown)
        XCTAssertEqual(host.published.last?["phase"] as? String, "cooldown")
    }

    func testFailoverFollowsTheOwnersOrderAndExclusions() {
        let host = FakeFailoverHost(servers: [
            ("awg-de", .init(engine: "awg", latencyMs: nil, reachable: false, carriesTraffic: false)),
            ("xray-de", .init(engine: "xray", latencyMs: 60, reachable: true, carriesTraffic: true)),
            ("xray-us", .init(engine: "xray", latencyMs: 150, reachable: true, carriesTraffic: true)),
            ("awg-nl", .init(engine: "awg", latencyMs: 20, reachable: true, carriesTraffic: true)),
        ], active: "awg-de")
        host.failoverBackupOrder = ["xray-de", "awg-nl", "xray-us"]
        host.failoverExcludedServers = ["xray-de"]
        let failover = NetWatchFailover(host: host)
        runTicks(failover, host, for: 120, until: { host.active != "awg-de" })
        XCTAssertEqual(host.switches, ["activate awg-nl failover"], "excluded first choice skipped, then the owner's next")
    }

    func testSingleServerOnlyRepairs() {
        let host = FakeFailoverHost(servers: [
            ("only", .init(engine: "xray", latencyMs: 50, reachable: true, carriesTraffic: false)),
        ], active: "only")
        let failover = NetWatchFailover(host: host)
        runTicks(failover, host, for: 60)
        XCTAssertTrue(host.actions.contains("sync-pf"))
        XCTAssertFalse(host.actions.contains("ping"))
        XCTAssertEqual(host.switches, [])
    }

    func testReturnsToThePreferredServerOnceItAnswers() {
        let host = awgAndXray()
        let failover = NetWatchFailover(host: host)
        runTicks(failover, host, for: 120, until: { host.active == "xray-de" })
        // The mobile network lets UDP through again.
        host.servers["awg-de"]?.reachable = true
        host.servers["awg-de"]?.carriesTraffic = true
        runTicks(failover, host, for: 1800, until: { host.active == "awg-de" })
        XCTAssertEqual(host.switches, ["activate xray-de failover", "activate awg-de failback"])
        XCTAssertEqual(failover.monitor.lastSwitch?.reason, .failback)
        XCTAssertEqual(host.actions.filter { $0 == "ping" }.count, 4, "one failover ping, three confirmations")
    }

    func testFailbackThatDoesNotCarryTrafficReturns() {
        let host = awgAndXray()
        let failover = NetWatchFailover(host: host)
        runTicks(failover, host, for: 120, until: { host.active == "xray-de" })
        host.servers["awg-de"]?.reachable = true  // handshakes, but traffic still dies
        runTicks(failover, host, for: 1800, until: { host.switches.count == 3 })
        XCTAssertEqual(host.switches, ["activate xray-de failover", "activate awg-de failback", "activate xray-de failover"])
        XCTAssertEqual(host.active, "xray-de")
        XCTAssertEqual(failover.monitor.failbackBackoff, 600)
    }

    func testFailbackSettingOffStaysOnTheFallback() {
        let host = awgAndXray()
        host.isFailbackEnabled = false
        let failover = NetWatchFailover(host: host)
        runTicks(failover, host, for: 120, until: { host.active == "xray-de" })
        host.servers["awg-de"]?.reachable = true
        host.servers["awg-de"]?.carriesTraffic = true
        runTicks(failover, host, for: 7200)
        XCTAssertEqual(host.switches, ["activate xray-de failover"])
        XCTAssertEqual(host.actions.filter { $0 == "ping" }.count, 1, "no failback checks at all")
    }

    func testSomeoneElseSwitchingWinsOverTheCycle() {
        let host = awgAndXray()
        host.onPing = { host.active = "xray-de"; host.preferred = "xray-de" }
        let failover = NetWatchFailover(host: host)
        runTicks(failover, host, for: 40, until: { host.actions.contains("ping") })
        XCTAssertEqual(host.switches, [])
        XCTAssertTrue(host.logs.contains { $0.contains("standing down") })
    }

    // MARK: Stale operations change nothing (stage 4)

    private func threeServers() -> FakeFailoverHost {
        FakeFailoverHost(servers: [
            ("awg-de", .init(engine: "awg", latencyMs: nil, reachable: false, carriesTraffic: false)),
            ("xray-de", .init(engine: "xray", latencyMs: 90, reachable: true, carriesTraffic: true)),
            ("xray-us", .init(engine: "xray", latencyMs: 150, reachable: true, carriesTraffic: true)),
        ], active: "awg-de")
    }

    /// Fails over to xray-de, lets awg-de recover, then runs ticks until the failback ping is running.
    private func hostReadyForFailbackPing() -> (FakeFailoverHost, NetWatchFailover) {
        let host = threeServers()
        let failover = NetWatchFailover(host: host)
        runTicks(failover, host, for: 120, until: { host.active == "xray-de" })
        host.servers["awg-de"]?.reachable = true
        host.servers["awg-de"]?.carriesTraffic = true
        return (host, failover)
    }

    func testManualChoiceDuringFailbackPingIsNotOverwritten() {
        let (host, failover) = hostReadyForFailbackPing()
        var pings = 0
        host.onPing = {
            // The owner picks xray-us by hand while the third (deciding) confirmation ping is in flight.
            pings += 1
            if pings == 3 { host.active = "xray-us"; host.preferred = "xray-us" }
        }
        runTicks(failover, host, for: 3600)
        XCTAssertEqual(host.switches, ["activate xray-de failover"], "a failback decided before the manual pick must not run")
        XCTAssertEqual(host.active, "xray-us")
    }

    func testProtectionTurnedOffDuringFailoverPingSwitchesNothing() {
        let host = threeServers()
        host.onPing = { host.isDesiredStateOn = false }
        let failover = NetWatchFailover(host: host)
        runTicks(failover, host, for: 120, until: { host.actions.contains("ping") })
        XCTAssertEqual(host.switches, [])
        XCTAssertEqual(host.active, "awg-de")
    }

    func testPauseStartedDuringFailoverPingSwitchesNothing() {
        let host = threeServers()
        host.onPing = { host.isCaptivePauseActive = true }
        let failover = NetWatchFailover(host: host)
        runTicks(failover, host, for: 120, until: { host.actions.contains("ping") })
        XCTAssertEqual(host.switches, [])
    }

    func testSettingsChangedDuringFailoverPingSwitchesNothing() {
        let host = threeServers()
        host.onPing = { host.failoverSettingsGeneration += 1 }   // owner toggled failover off and on again
        let failover = NetWatchFailover(host: host)
        runTicks(failover, host, for: 120, until: { host.actions.contains("ping") })
        XCTAssertEqual(host.switches, [])
    }

    func testNetworkLostDuringPingSwitchesNothing() {
        let host = threeServers()
        host.onPing = { host.hasPrimaryNetwork = false }
        let failover = NetWatchFailover(host: host)
        runTicks(failover, host, for: 120, until: { host.actions.contains("ping") })
        XCTAssertEqual(host.switches, [])
    }

    func testChangeInTheLastWindowIsCaughtByTheCLIUnderTheStateLock() {
        let host = threeServers()
        // After netwatch's own re-check, before the CLI locks: the owner picks another server.
        host.onActivateRequest = { host.active = "xray-us"; host.preferred = "xray-us" }
        let failover = NetWatchFailover(host: host)
        runTicks(failover, host, for: 120, until: { host.actions.contains { $0.hasPrefix("stale") } })
        XCTAssertTrue(host.actions.contains { $0.hasPrefix("stale xray-de") })
        XCTAssertEqual(host.switches, [])
        XCTAssertEqual(host.active, "xray-us")
        XCTAssertTrue(host.logs.contains { $0.contains("standing down") })
    }

    func testFailbackStillNeedsFifteenMinutesAndThreeConfirmations() {
        let (host, failover) = hostReadyForFailbackPing()
        let fellBackAt = host.now
        runTicks(failover, host, for: 1800, until: { host.active == "awg-de" })
        XCTAssertEqual(host.active, "awg-de")
        XCTAssertGreaterThanOrEqual(host.now.timeIntervalSince(fellBackAt), 15 * 60)
        XCTAssertEqual(host.actions.filter { $0 == "ping" }.count, 4, "one failover ping, three confirmations")
    }

    func testDisabledNeverProbesOrSwitches() {
        let host = awgAndXray()
        host.isFailoverEnabled = false
        let failover = NetWatchFailover(host: host)
        XCTAssertEqual(failover.tick(), FailoverPolicy().idleCheckInterval)
        runTicks(failover, host, for: 300)
        XCTAssertEqual(host.probes, 0)
        XCTAssertEqual(host.switches, [])
        XCTAssertEqual(host.published.last?["phase"] as? String, "idle")
    }

    func testTurningOffLogsOnceNotEveryTick() {
        let host = awgAndXray(awgCarries: true)
        let failover = NetWatchFailover(host: host)
        _ = failover.tick()
        host.isFailoverEnabled = false
        runTicks(failover, host, for: 300)
        XCTAssertEqual(host.logs.filter { $0.contains("idle") }.count, 1)
    }

    func testEveryStateTransitionIsLoggedOnce() {
        let host = awgAndXray(awgCarries: true)
        host.isFailoverEnabled = false
        let failover = NetWatchFailover(host: host)
        runTicks(failover, host, for: 120)
        host.isFailoverEnabled = true
        runTicks(failover, host, for: 120)
        host.isCaptivePauseActive = true
        runTicks(failover, host, for: 120)
        host.isCaptivePauseActive = false
        runTicks(failover, host, for: 120)
        XCTAssertEqual(host.logs, [
            "Failover: idle (disabled)",
            "Failover: monitoring the tunnel",
            "Failover: idle (protection off or paused)",
            "Failover: monitoring the tunnel",
        ])
    }

    func testPausedProtectionNeverSwitches() {
        let host = awgAndXray()
        host.isCaptivePauseActive = true
        let failover = NetWatchFailover(host: host)
        runTicks(failover, host, for: 300)
        XCTAssertEqual(host.probes, 0)
        XCTAssertEqual(host.switches, [])
    }

    func testPublishedStateUsesTheKeysTheCLIReads() {
        let host = awgAndXray(awgCarries: true)
        let failover = NetWatchFailover(host: host)
        _ = failover.tick()
        let state = host.published.last!
        XCTAssertEqual(Set(state.keys), [
            "phase", "updatedAt", "lastProbeOk", "lastProbeAt", "latencyMs", "consecutiveFailures",
            "cooldownUntil", "nextFailbackAt", "activeServerId", "preferredServerId", "lastSwitch",
        ])
        XCTAssertEqual(state["phase"] as? String, "healthy")
        XCTAssertEqual(state["lastProbeOk"] as? Bool, true)
        XCTAssertTrue(state["updatedAt"] is Int)
    }

    func testHealthyTunnelProbesAtTheRelaxedCadence() {
        let host = awgAndXray(awgCarries: true)
        let failover = NetWatchFailover(host: host)
        let delay = failover.tick()
        XCTAssertEqual(delay, FailoverPolicy().healthyProbeInterval - 0.2, accuracy: 0.01)
        XCTAssertEqual(failover.networkChanged(), FailoverPolicy().networkEventProbeDelay)
    }

    func testAdaptiveProbeIntervalBacksOffAfterSteadyHealthyAndResetsOnFailureOrNetworkChange() {
        let policy = FailoverPolicy()
        var monitor = FailoverMonitor(policy: policy)
        let t0 = Date(timeIntervalSince1970: 1_700_000_000)

        let normalCtx = FailoverContext(
            enabled: true, protectionWanted: true, hasNetwork: true,
            activeServerId: "srv-1", preferredServerId: "srv-1", serverCount: 2, engine: "xray",
            isLowPowerMode: false
        )
        let lowPowerCtx = FailoverContext(
            enabled: true, protectionWanted: true, hasNetwork: true,
            activeServerId: "srv-1", preferredServerId: "srv-1", serverCount: 2, engine: "xray",
            isLowPowerMode: true
        )

        // Initial healthy probe -> 20 s
        _ = monitor.record(probeOk: true, latencyMs: 40, startedAt: t0, now: t0, context: normalCtx)
        XCTAssertEqual(monitor.probeInterval(), 20)

        // Still under 5 min steady healthy -> 20 s
        let t200 = t0.addingTimeInterval(200)
        _ = monitor.record(probeOk: true, latencyMs: 42, startedAt: t200, now: t200, context: normalCtx)
        XCTAssertEqual(monitor.probeInterval(), 20)

        // Reaches 5 min steady healthy -> 45 s
        let t300 = t0.addingTimeInterval(300)
        _ = monitor.record(probeOk: true, latencyMs: 41, startedAt: t300, now: t300, context: normalCtx)
        XCTAssertEqual(monitor.probeInterval(), 45)

        // In Low Power Mode -> 60 s
        let t360 = t0.addingTimeInterval(360)
        _ = monitor.record(probeOk: true, latencyMs: 41, startedAt: t360, now: t360, context: lowPowerCtx)
        XCTAssertEqual(monitor.probeInterval(), 60)

        // First failure -> instant drop to 5 s (degraded) and healthySince cleared
        let t420 = t0.addingTimeInterval(420)
        _ = monitor.record(probeOk: false, latencyMs: nil, startedAt: t420, now: t420, context: normalCtx)
        XCTAssertEqual(monitor.probeInterval(), 5)
        XCTAssertNil(monitor.healthySince)

        // Recover -> back to 20 s until another 5 min passes
        let t425 = t0.addingTimeInterval(425)
        _ = monitor.record(probeOk: true, latencyMs: 50, startedAt: t425, now: t425, context: normalCtx)
        XCTAssertEqual(monitor.probeInterval(), 20)

        // Reach 5 min again, then networkChanged(now:) resets healthySince -> 20 s
        let t730 = t425.addingTimeInterval(305)
        _ = monitor.record(probeOk: true, latencyMs: 45, startedAt: t730, now: t730, context: normalCtx)
        XCTAssertEqual(monitor.probeInterval(), 45)
        monitor.networkChanged(now: t0)
        XCTAssertNil(monitor.healthySince)
        XCTAssertEqual(monitor.probeInterval(), 20)
    }
}
