import XCTest
@testable import NetWatchCore

private final class FakeGuardHost: KillSwitchGuardHost {
    var now = Date(timeIntervalSince1970: 1_000_000)
    var isDesiredStateOn = true
    var isLowPowerMode = false
    var hasPauseState = false
    var probe: KillSwitchProbe = .armed
    var rearmResults: [KillSwitchRearm] = []
    private(set) var rearmCalls = 0
    private(set) var logs: [String] = []
    private(set) var notifications: [String] = []

    func readKillSwitch() -> KillSwitchProbe { probe }
    func rearmKillSwitch() -> KillSwitchRearm {
        rearmCalls += 1
        return rearmResults.isEmpty ? .armed : rearmResults.removeFirst()
    }
    func log(_ message: String) { logs.append(message) }
    func notify(title: String, message: String) { notifications.append(title) }
}

final class KillSwitchGuardTests: XCTestCase {
    func testArmedKillSwitchIsLeftAlone() {
        let host = FakeGuardHost()
        let guardian = KillSwitchGuard(host: host)
        XCTAssertEqual(guardian.tick(), 15)
        host.isLowPowerMode = true
        XCTAssertEqual(guardian.tick(), 15)
        XCTAssertEqual(host.rearmCalls, 0)
        XCTAssertTrue(host.notifications.isEmpty)
    }

    func testDisarmedWhileWantedIsRearmedAndNotified() {
        let host = FakeGuardHost()
        host.probe = .disarmed("pf-disabled")
        host.rearmResults = [.rearmed("pf-disabled")]
        let guardian = KillSwitchGuard(host: host)
        XCTAssertEqual(guardian.tick(), guardian.policy.checkInterval)
        XCTAssertEqual(host.rearmCalls, 1)
        XCTAssertEqual(host.notifications, ["🛡️ Nukero"])
        XCTAssertTrue(host.logs.contains { $0.contains("re-armed") })
    }

    func testNothingIsTouchedWhenProtectionIsOffOrPaused() {
        for (desired, paused) in [(false, false), (true, true)] {
            let host = FakeGuardHost()
            host.isDesiredStateOn = desired
            host.hasPauseState = paused
            host.probe = .disarmed("pf-disabled")
            let guardian = KillSwitchGuard(host: host)
            _ = guardian.tick()
            XCTAssertEqual(host.rearmCalls, 0, "desired=\(desired) paused=\(paused)")
        }
    }

    func testUnreadablePFIsNeverRearmed() {
        let host = FakeGuardHost()
        host.probe = .unknown("pfctl -s info timed out")
        let guardian = KillSwitchGuard(host: host)
        _ = guardian.tick()
        _ = guardian.tick()
        XCTAssertEqual(host.rearmCalls, 0)
        XCTAssertEqual(host.logs.filter { $0.contains("cannot read") }.count, 1, "logged once, not every tick")
    }

    func testOffWinningTheRaceUnderTheLockIsRespected() {
        let host = FakeGuardHost()
        host.probe = .disarmed("anchor-rules-missing")
        host.rearmResults = [.notWanted]
        let guardian = KillSwitchGuard(host: host)
        XCTAssertEqual(guardian.tick(), guardian.policy.checkInterval)
        XCTAssertTrue(host.notifications.isEmpty)
        XCTAssertEqual(guardian.consecutiveFailures, 0)
    }

    func testFailuresBackOffAndNotifyOncePerEpisode() {
        let host = FakeGuardHost()
        host.probe = .disarmed("pf-disabled")
        host.rearmResults = Array(repeating: .failed("pfctl -E failed"), count: 7)
        let guardian = KillSwitchGuard(host: host)
        let delays = (0..<7).map { _ in guardian.tick() }
        XCTAssertEqual(delays, [15, 30, 60, 120, 300, 300, 300])
        XCTAssertEqual(host.notifications, ["⚠️ Nukero"])

        host.rearmResults = [.rearmed("pf-disabled")]
        XCTAssertEqual(guardian.tick(), guardian.policy.checkInterval)
        XCTAssertEqual(guardian.consecutiveFailures, 0)
        XCTAssertEqual(host.notifications, ["⚠️ Nukero", "🛡️ Nukero"])
    }

    func testRepeatedRearmsNotifyAtMostOncePerWindow() {
        let host = FakeGuardHost()
        host.probe = .disarmed("pf-disabled")
        let guardian = KillSwitchGuard(host: host)
        host.rearmResults = [.rearmed("pf-disabled")]
        _ = guardian.tick()
        host.now += 60
        host.rearmResults = [.rearmed("pf-disabled")]
        _ = guardian.tick()
        XCTAssertEqual(host.notifications.count, 1)

        host.now += guardian.policy.rearmNoticeInterval
        host.rearmResults = [.rearmed("pf-disabled")]
        _ = guardian.tick()
        XCTAssertEqual(host.notifications.count, 2)
        XCTAssertEqual(host.rearmCalls, 3, "every disarm is re-armed, only the notice is rate-limited")
    }
}
