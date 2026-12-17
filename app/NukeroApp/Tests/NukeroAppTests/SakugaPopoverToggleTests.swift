import XCTest
@testable import NukeroApp

final class SakugaPopoverToggleTests: XCTestCase {
    func testTriggerDoesNotReopenRightAfterOutsideClose() {
        let closed = Date(timeIntervalSince1970: 1_000)
        XCTAssertFalse(SakugaPopoverToggle.mayOpen(open: false, closedAt: closed, now: closed.addingTimeInterval(0.1)))
        XCTAssertTrue(SakugaPopoverToggle.mayOpen(open: false, closedAt: closed, now: closed.addingTimeInterval(1)))
        XCTAssertTrue(SakugaPopoverToggle.mayOpen(open: true, closedAt: closed, now: closed), "an open popover can always be closed")
        XCTAssertTrue(SakugaPopoverToggle.mayOpen(open: false, closedAt: .distantPast))
    }
}
