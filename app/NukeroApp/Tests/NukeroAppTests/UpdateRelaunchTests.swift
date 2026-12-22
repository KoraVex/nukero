import XCTest
@testable import NukeroApp

final class UpdateRelaunchTests: XCTestCase {
    @MainActor
    func testWaitsForSheetToDetachAfterDismissal() async {
        var events: [String] = []
        let ready = await AppRelauncher.prepareForUpdate(attempts: 2, flush: { events.append("flush") }, dismiss: {
            events.append("dismiss")
        }, blocked: {
            events.append("check")
            return events.count == 3
        })
        XCTAssertTrue(ready)
        XCTAssertEqual(events, ["flush", "dismiss", "check", "check"])
    }

    @MainActor
    func testFailedSaveKeepsUpdateSheetOpen() async {
        let ready = await AppRelauncher.prepareForUpdate(
            flush: { throw CocoaError(.fileWriteUnknown) },
            dismiss: { XCTFail("Sheet must remain available for retry") },
            blocked: { false })
        XCTAssertFalse(ready)
    }

    @MainActor
    func testPersistentModalPreventsRelaunch() async {
        let ready = await AppRelauncher.prepareForUpdate(attempts: 1, flush: {}, dismiss: {}, blocked: { true })
        XCTAssertFalse(ready)
    }
}
