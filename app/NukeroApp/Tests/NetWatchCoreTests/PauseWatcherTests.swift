import Foundation
import NetWatchCore
import XCTest

private final class FakePauseWatcherHost: PauseWatcherHost {
    var snapshot: PauseSnapshot?
    var clock = PauseClockSample(wallUnix: 1_700_000_000, sleepElapsedSec: 0)
    var captiveResults: [Bool] = []
    var rearmExitCodes: [Int32] = [0]
    var onRearmCall: ((Int) -> Void)?

    var rearmCalls = 0
    var clearedTokens: [String] = []
    var notifications: [(title: String, message: String)] = []
    var sleeps: [TimeInterval] = []
    var logs: [String] = []

    func readPauseSnapshot() -> PauseSnapshot? { snapshot }
    func clockSample() -> PauseClockSample { clock }

    func probeCaptivePortalSuccess(timeout: TimeInterval) -> Bool {
        if !captiveResults.isEmpty {
            return captiveResults.removeFirst()
        }
        return false
    }

    func runRearmOn(expectedToken: String, timeout: TimeInterval) -> Int32 {
        XCTAssertEqual(expectedToken, snapshot?.token)
        rearmCalls += 1
        onRearmCall?(rearmCalls)
        if !rearmExitCodes.isEmpty {
            return rearmExitCodes.removeFirst()
        }
        return 0
    }

    func clearPauseFilesAfterFailure(expectedToken: String) {
        clearedTokens.append(expectedToken)
        if snapshot?.token == expectedToken {
            snapshot = nil
        }
    }

    func notify(title: String, message: String) {
        notifications.append((title, message))
    }

    func sleep(_ seconds: TimeInterval) {
        sleeps.append(seconds)
    }

    func log(_ message: String) {
        logs.append(message)
    }
}

final class PauseWatcherTests: XCTestCase {
    func testIdleWhenNoPauseSnapshot() {
        var state = PauseWatcherState()
        let action = state.evaluate(snapshot: nil, clock: PauseClockSample(wallUnix: 1000, sleepElapsedSec: 0))
        XCTAssertEqual(action, .idle)
    }

    func testNTPWallClockJumpDoesNotTriggerFalseSleep() {
        var state = PauseWatcherState()
        let snap = PauseSnapshot(pauseUntil: 2000, token: "tok-1")

        // Initial tick at wall=1000, sleep=5
        let a1 = state.evaluate(snapshot: snap, clock: PauseClockSample(wallUnix: 1000, sleepElapsedSec: 5))
        XCTAssertEqual(a1, .wait(interval: 3.0, probeCaptive: true))

        // NTP jumps wall clock forward by +60s, but Mach sleep time did NOT advance
        let a2 = state.evaluate(snapshot: snap, clock: PauseClockSample(wallUnix: 1060, sleepElapsedSec: 5))
        XCTAssertEqual(a2, .wait(interval: 3.0, probeCaptive: true))
    }

    func testMachSleepDeltaExceeding10SecondsTriggersSleepRearm() {
        var state = PauseWatcherState()
        let snap = PauseSnapshot(pauseUntil: 2000, token: "tok-1")

        _ = state.evaluate(snapshot: snap, clock: PauseClockSample(wallUnix: 1000, sleepElapsedSec: 5))
        let a2 = state.evaluate(snapshot: snap, clock: PauseClockSample(wallUnix: 1020, sleepElapsedSec: 16.5))
        XCTAssertEqual(a2, .rearm(reason: .sleep, token: "tok-1"))
    }

    func testPowerWakeEventTriggersSleepRearmImmediately() {
        var state = PauseWatcherState()
        let snap = PauseSnapshot(pauseUntil: 2000, token: "tok-1")

        let a = state.evaluate(
            snapshot: snap,
            clock: PauseClockSample(wallUnix: 1005, sleepElapsedSec: 0),
            wokeFromPowerEvent: true
        )
        XCTAssertEqual(a, .rearm(reason: .sleep, token: "tok-1"))
    }

    func testDoubleCaptiveSuccessTriggersRearmAndFailureResetsStreak() {
        var state = PauseWatcherState()
        let snap = PauseSnapshot(pauseUntil: 2000, token: "tok-1")
        _ = state.evaluate(snapshot: snap, clock: PauseClockSample(wallUnix: 1000, sleepElapsedSec: 0))

        // First success -> wait 2s
        let r1 = state.recordCaptiveProbeResult(true, snapshot: snap)
        XCTAssertEqual(r1, .wait(interval: 2.0, probeCaptive: false))
        XCTAssertEqual(state.consecutiveSuccess, 1)

        // Failure resets streak -> wait 3s
        let r2 = state.recordCaptiveProbeResult(false, snapshot: snap)
        XCTAssertEqual(r2, .wait(interval: 3.0, probeCaptive: false))
        XCTAssertEqual(state.consecutiveSuccess, 0)

        // Two consecutive successes -> rearm
        XCTAssertEqual(state.recordCaptiveProbeResult(true, snapshot: snap), .wait(interval: 2.0, probeCaptive: false))
        XCTAssertEqual(state.recordCaptiveProbeResult(true, snapshot: snap), .rearm(reason: .captiveSuccess, token: "tok-1"))
    }

    func testCaptivePortalHTTPParserStrictStatusAndBody() {
        XCTAssertTrue(CaptivePortalProbe.parseHTTPResponse("HTTP/1.0 200 OK\r\n\r\n<HTML><HEAD><TITLE>Success</TITLE></HEAD><BODY>Success</BODY></HTML>"))
        XCTAssertTrue(CaptivePortalProbe.parseHTTPResponse("HTTP/1.1 200 OK\r\nContent-Type: text/html\r\n\r\n<TITLE>Success</TITLE>"))
        XCTAssertFalse(CaptivePortalProbe.parseHTTPResponse("HTTP/1.1 302 Found\r\nLocation: http://login.wifi/\r\n\r\n<BODY>Success</BODY>"))
        XCTAssertFalse(CaptivePortalProbe.parseHTTPResponse("HTTP/1.1 200 OK\r\n\r\n<html>Please log in to hotel Wi-Fi</html>"))
        XCTAssertFalse(CaptivePortalProbe.parseHTTPResponse("not an http response"))
    }

    func testNetWatchPauseWatcherRearmsOnTimerExpiryAndNotifies() {
        let host = FakePauseWatcherHost()
        host.snapshot = PauseSnapshot(pauseUntil: 1_700_000_300, token: "tok-1")
        host.clock = PauseClockSample(wallUnix: 1_700_000_301, sleepElapsedSec: 0)
        host.rearmExitCodes = [0]

        let watcher = NetWatchPauseWatcher(host: host)
        let nextDelay = watcher.tick()

        XCTAssertNil(nextDelay)
        XCTAssertEqual(host.rearmCalls, 1)
        XCTAssertEqual(host.notifications.count, 1)
        XCTAssertTrue(host.notifications[0].message.contains("истекло"))
    }

    func testNetWatchPauseWatcherRetriesAndClearsAfterExhaustedAttempts() {
        let host = FakePauseWatcherHost()
        host.snapshot = PauseSnapshot(pauseUntil: 1_700_000_000, token: "tok-fail")
        host.clock = PauseClockSample(wallUnix: 1_700_000_050, sleepElapsedSec: 0)
        host.rearmExitCodes = [1, 1, 1]

        let watcher = NetWatchPauseWatcher(host: host)
        let nextDelay = watcher.tick()

        XCTAssertNil(nextDelay)
        XCTAssertEqual(host.rearmCalls, 3)
        XCTAssertEqual(host.sleeps, [5.0, 5.0])
        XCTAssertEqual(host.clearedTokens, ["tok-fail"])
        XCTAssertNil(host.snapshot)
        XCTAssertEqual(host.notifications.count, 1)
        XCTAssertTrue(host.notifications[0].message.contains("Не удалось"))
    }

    func testNetWatchPauseWatcherExitsEarlyIfClearedBetweenRetries() {
        let host = FakePauseWatcherHost()
        host.snapshot = PauseSnapshot(pauseUntil: 1_700_000_000, token: "tok-clear")
        host.clock = PauseClockSample(wallUnix: 1_700_000_050, sleepElapsedSec: 0)
        host.rearmExitCodes = [1, 0]
        host.onRearmCall = { call in
            if call == 1 {
                host.snapshot = nil
            }
        }

        let watcher = NetWatchPauseWatcher(host: host)
        let nextDelay = watcher.tick()

        XCTAssertNil(nextDelay)
        XCTAssertEqual(host.rearmCalls, 1)
        XCTAssertTrue(host.clearedTokens.isEmpty)
        XCTAssertTrue(host.notifications.isEmpty)
    }

    func testNetWatchPauseWatcherContinuesIfTokenExtendedDuringRetries() {
        let host = FakePauseWatcherHost()
        host.snapshot = PauseSnapshot(pauseUntil: 1_700_000_000, token: "tok-old")
        host.clock = PauseClockSample(wallUnix: 1_700_000_050, sleepElapsedSec: 0)
        host.rearmExitCodes = [1]
        host.onRearmCall = { _ in
            host.snapshot = PauseSnapshot(pauseUntil: 1_700_000_900, token: "tok-new")
        }

        let watcher = NetWatchPauseWatcher(host: host)
        let nextDelay = watcher.tick()

        XCTAssertEqual(nextDelay, 2.0)
        XCTAssertEqual(watcher.state.trackedToken, "tok-new")
        XCTAssertTrue(host.clearedTokens.isEmpty)
    }
}
