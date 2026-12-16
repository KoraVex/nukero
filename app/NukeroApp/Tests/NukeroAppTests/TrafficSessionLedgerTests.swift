import XCTest
@testable import NukeroApp

final class TrafficSessionLedgerTests: XCTestCase {
    private func conn(_ id: String, app: String, down: Int64, up: Int64 = 0, proxy: Bool = true) -> ClashConnection {
        ClashConnection(
            id: id,
            metadata: ClashMetadata(processPath: "/Applications/\(app).app/Contents/MacOS/\(app)"),
            upload: up,
            download: down,
            start: "",
            chains: [proxy ? "xray-upstream" : "direct"]
        )
    }

    private func ingest(_ ledger: inout TrafficSessionLedger, _ conns: [ClashConnection], total: Int64) {
        ledger.ingest(connections: conns, downloadTotal: total, uploadTotal: 0) { c in
            URL(fileURLWithPath: c.metadata.processPath ?? "").lastPathComponent
        }
    }

    func testCountsGrowthPerConnectionOnce() {
        var ledger = TrafficSessionLedger()
        ingest(&ledger, [conn("a", app: "Safari", down: 100), conn("b", app: "Telegram", down: 50)], total: 150)
        ingest(&ledger, [conn("a", app: "Safari", down: 400), conn("b", app: "Telegram", down: 50)], total: 450)
        XCTAssertEqual(ledger.bytesByApp["Safari"], 400)
        XCTAssertEqual(ledger.bytesByApp["Telegram"], 50)
    }

    func testClosedConnectionsKeepTheirBytes() {
        var ledger = TrafficSessionLedger()
        ingest(&ledger, [conn("a", app: "Safari", down: 300)], total: 300)
        ingest(&ledger, [conn("c", app: "Safari", down: 20)], total: 320)
        XCTAssertEqual(ledger.bytesByApp["Safari"], 320)
    }

    func testDirectTrafficIsSeparate() {
        var ledger = TrafficSessionLedger()
        ingest(&ledger, [conn("a", app: "Safari", down: 100), conn("d", app: "Music", down: 70, proxy: false)], total: 170)
        XCTAssertEqual(ledger.directBytes, 70)
        XCTAssertNil(ledger.bytesByApp["Music"])
    }

    func testTotalsDropStartsANewSession() {
        var ledger = TrafficSessionLedger()
        ingest(&ledger, [conn("a", app: "Safari", down: 900)], total: 900)
        ingest(&ledger, [conn("z", app: "Telegram", down: 10)], total: 10)
        XCTAssertNil(ledger.bytesByApp["Safari"])
        XCTAssertEqual(ledger.bytesByApp["Telegram"], 10)
        XCTAssertEqual(ledger.sessionTotal, 10)
    }

    func testTopAppsRestCoversTheSessionTotal() {
        var ledger = TrafficSessionLedger()
        ingest(&ledger, [
            conn("1", app: "A", down: 500), conn("2", app: "B", down: 300),
            conn("3", app: "C", down: 100), conn("4", app: "D", down: 50),
        ], total: 2_000)
        let top = ledger.topApps(3)
        XCTAssertEqual(top.apps.map(\.name), ["A", "B", "C"])
        XCTAssertEqual(top.rest, 1_100)
    }

    func testSpeedHistoryIsBounded() {
        var ledger = TrafficSessionLedger()
        for i in 0..<30 { ledger.recordSpeed(download: Int64(i), upload: -1) }
        XCTAssertEqual(ledger.downloadHistory.count, TrafficSessionLedger.historyLength)
        XCTAssertEqual(ledger.downloadHistory.last, 29)
        XCTAssertEqual(ledger.uploadHistory.last, 0)
    }

    func testDisplayNameDropsUserSuffixAndFoldsWebKit() {
        XCTAssertEqual(TrafficSessionLedger.displayName("com.apple.WebKit.Networking (someone)"), "Safari / WebKit")
        XCTAssertEqual(TrafficSessionLedger.displayName("Telegram (someone)"), "Telegram")
        XCTAssertEqual(TrafficSessionLedger.displayName("claude"), "claude")
        XCTAssertEqual(TrafficSessionLedger.displayName("Foo (Beta) Helper"), "Foo (Beta) Helper")
    }
}
