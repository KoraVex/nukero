import XCTest
@testable import NukeroApp

final class ServerDisplayNameTests: XCTestCase {
    func testLeadingFlagIsSplitOff() {
        let parts = ServerDisplayName.split("🇩🇪 Германия · свой")
        XCTAssertEqual(parts.flag, "🇩🇪")
        XCTAssertEqual(parts.title, "Германия · свой")
    }

    func testCountryNameGivesFlagWithoutChangingTitle() {
        let parts = ServerDisplayName.split("Финляндия · Хельсинки")
        XCTAssertEqual(parts.flag, "🇫🇮")
        XCTAssertEqual(parts.title, "Финляндия · Хельсинки")
    }

    func testUnknownNameHasNoFlag() {
        XCTAssertNil(ServerDisplayName.split("Work relay").flag)
        XCTAssertEqual(ServerDisplayName.split("🇩🇪").title, "🇩🇪")
    }
}
