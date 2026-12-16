import XCTest
@testable import NukeroApp

final class ServerGroupLayoutTests: XCTestCase {
    func testStoredOrderWinsAndNewGroupsAreAppended() {
        let order = ServerGroupLayout.ordered(available: ["own", "a", "b", "c"], stored: ["b", "gone", "own", "b"])
        XCTAssertEqual(order, ["b", "own", "a", "c"])
    }

    func testMoveClampsAndRoundTrips() {
        let order = ["own", "a", "b"]
        XCTAssertEqual(ServerGroupLayout.move(order, from: 2, to: 0), ["b", "own", "a"])
        XCTAssertEqual(ServerGroupLayout.move(order, from: 0, to: 9), ["a", "b", "own"])
        XCTAssertEqual(ServerGroupLayout.move(order, from: 5, to: 0), order)
        XCTAssertEqual(ServerGroupLayout.decode(ServerGroupLayout.encode(order)), order)
        XCTAssertEqual(ServerGroupLayout.decode(""), [])
    }
}
