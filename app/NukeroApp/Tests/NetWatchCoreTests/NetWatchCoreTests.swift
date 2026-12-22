import XCTest
@testable import NetWatchCore

private final class FakeHost: NetWatchHost {
    var isCLIExecutable = true
    var isDesiredStateOn = true
    var hasPauseState = false
    var isCaptivePauseActive = false
    var activeServerMetadata: Data?
    var running: Set<String> = ["com.nukero.xray", "com.nukero.awg", "com.nukero.singbox"]
    private(set) var actions: [String] = []

    func isDaemonRunning(_ label: String) -> Bool { running.contains(label) }
    func kickstart(_ label: String) { actions.append("kickstart \(label)") }
    func runCLI(_ args: [String], timeout: TimeInterval) { actions.append("cli \(args.joined(separator: " "))") }
    func log(_ message: String) {}
}

final class NetWatchSchedulerTests: XCTestCase {
    private let t0 = Date(timeIntervalSince1970: 1_000_000)

    func testDirectoryWatchRetryAndUnknownState() {
        var retry = DirectoryWatchRetry()
        XCTAssertEqual((0..<6).map { _ in retry.nextDelay() }, [1, 2, 4, 8, 15, 15])
        for raw in [nil, "", "error", "ON"] {
            XCTAssertEqual(NetWatchDesiredState(raw: raw).pollDelay(active: 30, watching: true), 15)
        }
        XCTAssertEqual(NetWatchDesiredState(raw: "off\n").pollDelay(active: 30, watching: true), 600)
        XCTAssertEqual(NetWatchDesiredState.off.pollDelay(active: 30, watching: false), 15)
        XCTAssertEqual(NetWatchDesiredState.on.pollDelay(active: 5, watching: true), 5)
    }

    func testLongRecoveryMergesWakeAndIPv4WithoutEchoLoop() {
        var scheduler = NetWatchScheduler()
        _ = scheduler.wake()
        XCTAssertNotNil(scheduler.beginRecovery())
        XCTAssertFalse(scheduler.networkChanged(keys: ["State:/Network/Global/DNS"], now: t0))
        for _ in 0..<100 {
            _ = scheduler.wake()
            _ = scheduler.networkChanged(keys: ["State:/Network/Global/IPv4"], now: t0)
            XCTAssertNil(scheduler.beginRecovery())
        }
        XCTAssertTrue(scheduler.endRecovery(syncedAt: t0))
        let request = scheduler.beginRecovery()
        XCTAssertEqual(request?.wake, true)
        XCTAssertEqual(request?.reasons.count, 2)
        XCTAssertFalse(scheduler.endRecovery(syncedAt: nil))
    }

    func testWakeFollowedByNetworkChangeKeepsWakeRecovery() {
        // After sleep Wi-Fi rejoins within the debounce window; the wake must not be lost.
        var scheduler = NetWatchScheduler()
        XCTAssertTrue(scheduler.wake())
        XCTAssertTrue(scheduler.networkChanged(keys: ["State:/Network/Global/IPv4"], now: t0))
        let request = scheduler.fire()
        XCTAssertEqual(request?.wake, true)
        XCTAssertEqual(request?.reasons, ["wake", "network-change(State:/Network/Global/IPv4)"])
    }

    func testNetworkChangeFollowedByWakeKeepsWakeRecovery() {
        var scheduler = NetWatchScheduler()
        XCTAssertTrue(scheduler.networkChanged(keys: ["State:/Network/Global/IPv4"], now: t0))
        XCTAssertTrue(scheduler.wake())
        XCTAssertEqual(scheduler.fire()?.wake, true)
    }

    func testFireConsumesThePendingRequest() {
        var scheduler = NetWatchScheduler()
        _ = scheduler.wake()
        XCTAssertNotNil(scheduler.fire())
        XCTAssertNil(scheduler.fire())
        _ = scheduler.networkChanged(keys: ["State:/Network/Global/IPv4"], now: t0)
        XCTAssertEqual(scheduler.fire()?.wake, false, "a consumed wake must not leak into the next request")
    }

    func testRepeatedReasonsAreNotDuplicated() {
        var scheduler = NetWatchScheduler()
        let keys = ["State:/Network/Global/IPv4"]
        _ = scheduler.networkChanged(keys: keys, now: t0)
        _ = scheduler.networkChanged(keys: keys, now: t0)
        XCTAssertEqual(scheduler.fire()?.reasons.count, 1)
    }

    func testDNSEchoOfOwnSyncIsIgnored() {
        var scheduler = NetWatchScheduler()
        scheduler.syncCompleted(at: t0)
        let dns = ["State:/Network/Global/DNS"]
        XCTAssertFalse(scheduler.networkChanged(keys: dns, now: t0.addingTimeInterval(2)))
        XCTAssertNil(scheduler.fire())
        XCTAssertTrue(scheduler.networkChanged(keys: dns, now: t0.addingTimeInterval(NetWatchScheduler.dnsEchoCooldown + 0.1)))
    }

    func testDNSEchoCooldownNeverSwallowsAPendingWake() {
        var scheduler = NetWatchScheduler()
        scheduler.syncCompleted(at: t0)
        _ = scheduler.wake()
        XCTAssertFalse(scheduler.networkChanged(keys: ["State:/Network/Global/DNS"], now: t0.addingTimeInterval(1)))
        XCTAssertEqual(scheduler.fire()?.wake, true)
    }

    func testIPv4ChangeIsNeverCooledDown() {
        var scheduler = NetWatchScheduler()
        scheduler.syncCompleted(at: t0)
        XCTAssertTrue(scheduler.networkChanged(keys: ["State:/Network/Global/IPv4", "State:/Network/Global/DNS"], now: t0))
    }
}

final class NetWatchLogRotationTests: XCTestCase {
    func testOversizedLogRotatesToPrivateBackup() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let log = dir.appendingPathComponent("nukero-netwatch.log").path
        let previousUmask = umask(0)
        defer { umask(previousUmask) }
        XCTAssertTrue(FileManager.default.createFile(atPath: log, contents: Data(repeating: 0x61, count: 100), attributes: [.posixPermissions: 0o644]))

        XCTAssertFalse(NetWatchLogRotation.rotateIfNeeded(path: log, maxBytes: 200))
        XCTAssertTrue(NetWatchLogRotation.rotateIfNeeded(path: log, maxBytes: 50))

        let backupAttrs = try FileManager.default.attributesOfItem(atPath: log + ".1")
        XCTAssertEqual((backupAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o640)
        XCTAssertEqual((backupAttrs[.size] as? NSNumber)?.intValue, 100)
        let liveAttrs = try FileManager.default.attributesOfItem(atPath: log)
        XCTAssertEqual((liveAttrs[.size] as? NSNumber)?.intValue, 0)
    }
}

final class NetWatchRecoveryTests: XCTestCase {
    func testExpiredPauseIsResumedAfterWakeEvenWithNetworkChange() {
        var scheduler = NetWatchScheduler()
        _ = scheduler.wake()
        _ = scheduler.networkChanged(keys: ["State:/Network/Global/IPv4"], now: Date())
        let host = FakeHost()
        host.hasPauseState = true
        host.isCaptivePauseActive = true
        XCTAssertFalse(NetWatchRecovery.run(scheduler.fire()!, host: host))
        XCTAssertEqual(host.actions, ["cli resume-if-expired"])
    }

    func testWakeRevivesOnlyStoppedActiveEngineThenSyncs() {
        let host = FakeHost()
        host.activeServerMetadata = Data(#"{"engine": "awg"}"#.utf8)
        host.running = ["com.nukero.xray"]
        XCTAssertTrue(NetWatchRecovery.run(NetWatchRequest(wake: true, reasons: ["wake"]), host: host))
        XCTAssertEqual(host.actions, [
            "kickstart com.nukero.awg",
            "kickstart com.nukero.singbox",
            "cli dns-sync",
            "cli server sync-pf",
        ])
    }

    func testNetworkChangeOnlyNeverKickstarts() {
        let host = FakeHost()
        host.running = []
        XCTAssertTrue(NetWatchRecovery.run(NetWatchRequest(wake: false, reasons: ["network-change"]), host: host))
        XCTAssertEqual(host.actions, ["cli dns-sync", "cli server sync-pf"])
    }

    func testDesiredOffDoesNothing() {
        let host = FakeHost()
        host.isDesiredStateOn = false
        host.running = []
        XCTAssertFalse(NetWatchRecovery.run(NetWatchRequest(wake: true, reasons: ["wake"]), host: host))
        XCTAssertEqual(host.actions, [])
    }

    func testMissingCLIDoesNothing() {
        let host = FakeHost()
        host.isCLIExecutable = false
        host.running = []
        XCTAssertFalse(NetWatchRecovery.run(NetWatchRequest(wake: true, reasons: ["wake"]), host: host))
        XCTAssertEqual(host.actions, [])
    }

    func testManagedDaemonsDefaultToXrayAndIgnoreUnknownEngines() {
        XCTAssertEqual(NetWatchRecovery.managedDaemons(activeServerMetadata: nil), ["com.nukero.xray", "com.nukero.singbox"])
        XCTAssertEqual(NetWatchRecovery.managedDaemons(activeServerMetadata: Data("not json".utf8)), ["com.nukero.xray", "com.nukero.singbox"])
        XCTAssertEqual(NetWatchRecovery.managedDaemons(activeServerMetadata: Data(#"{"engine": "evil"}"#.utf8)), ["com.nukero.xray", "com.nukero.singbox"])
        XCTAssertEqual(NetWatchRecovery.managedDaemons(activeServerMetadata: Data(#"{"engine": "awg"}"#.utf8)), ["com.nukero.awg", "com.nukero.singbox"])
    }
}
