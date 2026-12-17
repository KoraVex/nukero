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

final class SakugaVFXNoticeTests: XCTestCase {
    func testPortedSakugaVFXCodeShipsItsMITNotice() {
        let notice = BundledLicense.appNotices.first { $0.id == "sakuga-vfx.LICENSE" }
        XCTAssertNotNil(notice)
        XCTAssertNil(notice?.url)
        XCTAssertTrue(notice?.inlineText?.contains("MIT License") == true)
        XCTAssertTrue(notice?.inlineText?.contains("Permission is hereby granted") == true)
    }

    func testComboWordsParse() {
        for word in [SakugaWord.shakin, .kiraan, .gigigi, .zubaan] {
            let shape = SakugaWordShape.shape(for: word)
            XCTAssertFalse(shape.path.isEmpty, "\(word)")
            XCTAssertGreaterThan(shape.path.boundingRect.width, 100, "\(word)")
        }
    }
}
