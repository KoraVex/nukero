import Foundation
import XCTest
@testable import NukeroApp

final class ProcessStartTimeTests: XCTestCase {
    func testOwnProcessStartIsInThePast() throws {
        let start = try XCTUnwrap(ProcessStartTime.startDate(pid: getpid()))
        XCTAssertLessThanOrEqual(start, Date())
        XCTAssertGreaterThan(start, Date().addingTimeInterval(-24 * 3600))
    }

    func testInvalidPidsReturnNil() {
        XCTAssertNil(ProcessStartTime.startDate(pid: 0))
        XCTAssertNil(ProcessStartTime.startDate(pid: -5))
        XCTAssertNil(ProcessStartTime.startDate(pid: Int32.max))
    }

    func testElapsedFormatting() {
        let now = Date(timeIntervalSince1970: 10_000)
        XCTAssertEqual(VGFormatters.formatElapsed(since: now.addingTimeInterval(-65), now: now), "01:05")
        XCTAssertEqual(VGFormatters.formatElapsed(since: now.addingTimeInterval(-3_725), now: now), "1:02:05")
        XCTAssertEqual(VGFormatters.formatElapsed(since: now.addingTimeInterval(30), now: now), "00:00")
    }
}
