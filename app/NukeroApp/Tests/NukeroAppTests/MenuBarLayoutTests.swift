import XCTest
@testable import NukeroApp

final class MenuBarLayoutTests: XCTestCase {
    func testMenuBarProtocolIsShownOnceWithoutRenamingCustomProfiles() {
        let header = MenuBarServerHeader(name: "🇩🇪 Германия · свой (AmneziaWG)", protocolName: "amneziawg")
        XCTAssertEqual(header.name, "🇩🇪 Германия · свой")
        XCTAssertEqual(header.protocolLabel, "AmneziaWG")

        let custom = MenuBarServerHeader(name: "VLESS (резерв)", protocolName: "vless")
        XCTAssertEqual(custom.name, "VLESS (резерв)")
        XCTAssertNil(custom.protocolLabel)
        XCTAssertNil(MenuBarServerHeader(name: "Сервер не выбран", protocolName: nil).protocolLabel)
    }

    func testMenuBarDisclosureFitsRowsAndReservesSearchSpace() {
        let short = MenuBarServerListLayout(count: 3)
        XCTAssertEqual(short.viewportHeight, 94)
        XCTAssertEqual(short.height, 111)
        let ten = MenuBarServerListLayout(count: 10)
        XCTAssertFalse(ten.hasSearch)
        let searchable = MenuBarServerListLayout(count: 11)
        XCTAssertTrue(searchable.hasSearch)
        XCTAssertEqual(searchable.height - ten.height, 40)
        XCTAssertEqual(searchable.height, MenuBarServerListLayout(count: 500).height)
    }
}
