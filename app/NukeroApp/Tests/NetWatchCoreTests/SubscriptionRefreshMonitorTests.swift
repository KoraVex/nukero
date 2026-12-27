import Foundation
import NetWatchCore
import XCTest

final class SubscriptionRefreshMonitorTests: XCTestCase {
    func testDueCandidatesRespectIntervalPauseWakeAndBackoff() {
        var monitor = SubscriptionRefreshMonitor()
        let c1 = SubscriptionRefreshCandidate(id: "s1", updatedAt: 1000, updateIntervalHours: 2)
        let c2 = SubscriptionRefreshCandidate(id: "s2", updatedAt: 1000, updateIntervalHours: 12)

        // Too early (only 1h elapsed)
        XCTAssertEqual(
            monitor.dueSubscriptionIds(candidates: [c1, c2], now: 1000 + 3600, captivePauseActive: false, inWakeGrace: false, desiredOn: true, hasNetwork: true),
            []
        )

        // 2h elapsed -> c1 due, c2 not due
        let t2h: TimeInterval = 1000 + 2 * 3600
        XCTAssertEqual(
            monitor.dueSubscriptionIds(candidates: [c1, c2], now: t2h, captivePauseActive: false, inWakeGrace: false, desiredOn: true, hasNetwork: true),
            ["s1"]
        )

        // Captive pause or wake grace skips all
        XCTAssertEqual(
            monitor.dueSubscriptionIds(candidates: [c1, c2], now: t2h, captivePauseActive: true, inWakeGrace: false, desiredOn: true, hasNetwork: true),
            []
        )
        XCTAssertEqual(
            monitor.dueSubscriptionIds(candidates: [c1, c2], now: t2h, captivePauseActive: false, inWakeGrace: true, desiredOn: true, hasNetwork: true),
            []
        )
        for (on, online) in [(false, false), (false, true), (true, false)] {
            XCTAssertTrue(monitor.dueSubscriptionIds(
                candidates: [c1, c2], now: t2h, captivePauseActive: false, inWakeGrace: false,
                desiredOn: on, hasNetwork: online
            ).isEmpty)
        }

        // Error backoff: 1h
        monitor.recordResult(id: "s1", succeeded: false, now: t2h)
        XCTAssertEqual(
            monitor.dueSubscriptionIds(candidates: [c1], now: t2h + 1800, captivePauseActive: false, inWakeGrace: false, desiredOn: true, hasNetwork: true),
            []
        )
        XCTAssertEqual(
            monitor.dueSubscriptionIds(candidates: [c1], now: t2h + 3600, captivePauseActive: false, inWakeGrace: false, desiredOn: true, hasNetwork: true),
            ["s1"]
        )
    }
}
