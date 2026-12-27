import XCTest
@testable import NukeroApp

final class TrafficHistoryTests: XCTestCase {
    private var calendar: Calendar = {
        var c = Calendar(identifier: .gregorian)
        c.timeZone = TimeZone(identifier: "UTC")!
        return c
    }()

    private func day(_ d: Int, hour: Int = 12) -> Date {
        calendar.date(from: DateComponents(year: 2026, month: 3, day: d, hour: hour))!
    }

    private func ingest(
        _ h: inout TrafficHistory, pid: Int? = 100, down: Int64, up: Int64 = 0,
        conns: [TrafficHistory.Connection] = [], server: String? = "srv-a", at date: Date
    ) {
        h.ingest(pid: pid, downloadTotal: down, uploadTotal: up, connections: conns, serverId: server, at: date, calendar: calendar)
    }

    func testFirstSampleCountsNothingThenGrowthIsCounted() {
        var h = TrafficHistory()
        ingest(&h, down: 5_000, up: 1_000, at: day(1))
        XCTAssertTrue(h.isEmpty, "bytes counted before the first sample are of unknown date")
        ingest(&h, down: 8_000, up: 1_500, at: day(1))
        let s = h.summary(days: 1, now: day(1), calendar: calendar)
        XCTAssertEqual(s.download, 3_000)
        XCTAssertEqual(s.upload, 500)
        XCTAssertEqual(s.tunnel, 3_500)
        XCTAssertEqual(h.servers(days: 1, now: day(1), calendar: calendar), [.init(serverId: "srv-a", bytes: 3_500)])
    }

    func testCounterDropStartsNewSessionAndPidLagDoesNotDoubleCount() {
        var h = TrafficHistory()
        ingest(&h, pid: 100, down: 10_000, at: day(1))
        // sing-box restarted; the status poll still reports the old PID.
        ingest(&h, pid: 100, down: 2_000, at: day(1))
        XCTAssertEqual(h.summary(days: 1, now: day(1), calendar: calendar).total, 2_000)
        // The poll catches up with the new PID: the same session continues, nothing is counted twice.
        ingest(&h, pid: 200, down: 2_500, at: day(1))
        XCTAssertEqual(h.summary(days: 1, now: day(1), calendar: calendar).total, 2_500)
    }

    func testNewPidWithHigherCountersIsANewSession() {
        var h = TrafficHistory()
        ingest(&h, pid: 100, down: 1_000, at: day(1))
        ingest(&h, pid: 200, down: 4_000, at: day(1))
        XCTAssertEqual(h.summary(days: 1, now: day(1), calendar: calendar).total, 4_000,
                       "a new sing-box process counts its whole total, even when it passed the old one")
    }

    func testEndSessionCountsTheNextProcessFromZero() {
        var h = TrafficHistory()
        ingest(&h, pid: 100, down: 1_000, at: day(1))
        h.endSession()
        ingest(&h, pid: 300, down: 700, at: day(2))
        XCTAssertEqual(h.summary(days: 1, now: day(2), calendar: calendar).total, 700)
    }

    func testForgetCursorSkipsTheGap() {
        var h = TrafficHistory()
        ingest(&h, down: 1_000, at: day(1))
        h.forgetCursor()
        ingest(&h, down: 50_000, at: day(1))
        XCTAssertTrue(h.isEmpty)
        ingest(&h, down: 50_100, at: day(1))
        XCTAssertEqual(h.summary(days: 1, now: day(1), calendar: calendar).total, 100)
    }

    func testDirectShareComesFromDirectConnectionsOnly() {
        var h = TrafficHistory()
        ingest(&h, down: 0, conns: [.init(id: "d1", bytes: 100, isProxy: false)], at: day(1))
        ingest(&h, down: 1_000, conns: [
            .init(id: "d1", bytes: 400, isProxy: false),
            .init(id: "d2", bytes: 50, isProxy: false),
            .init(id: "p1", bytes: 900, isProxy: true),
        ], at: day(1))
        let s = h.summary(days: 1, now: day(1), calendar: calendar)
        XCTAssertEqual(s.direct, 350)
        XCTAssertEqual(s.tunnel, 650)
        XCTAssertEqual(h.servers(days: 1, now: day(1), calendar: calendar).first?.bytes, 650)
    }

    func testDirectNeverExceedsTotalGrowth() {
        var h = TrafficHistory()
        ingest(&h, down: 0, at: day(1))
        ingest(&h, down: 10, conns: [.init(id: "d1", bytes: 9_999, isProxy: false)], at: day(1))
        let s = h.summary(days: 1, now: day(1), calendar: calendar)
        XCTAssertEqual(s.direct, 10)
        XCTAssertEqual(s.tunnel, 0)
        XCTAssertTrue(h.servers(days: 1, now: day(1), calendar: calendar).isEmpty)
    }

    func testDaysServersAndSeries() {
        var h = TrafficHistory()
        ingest(&h, down: 0, at: day(1))
        ingest(&h, down: 100, server: "srv-a", at: day(1))
        ingest(&h, down: 400, server: "srv-b", at: day(3))
        ingest(&h, down: 450, server: nil, at: day(3))
        let series = h.dailySeries(days: 3, now: day(3), calendar: calendar)
        XCTAssertEqual(series.map(\.total), [100, 0, 350])
        XCTAssertEqual(h.servers(days: 3, now: day(3), calendar: calendar).map(\.serverId),
                       ["srv-b", "srv-a", TrafficHistory.unknownServer])
        XCTAssertEqual(h.summary(days: 1, now: day(3), calendar: calendar).total, 350)
    }

    func testGlitchDeltaIsIgnored() {
        var h = TrafficHistory()
        ingest(&h, down: 0, at: day(1))
        ingest(&h, down: TrafficHistory.maxDeltaPerSample + 1, at: day(1))
        XCTAssertTrue(h.isEmpty)
    }

    func testSparseHistoryExpiresByDateAndClampsImpossibleCounters() throws {
        var h = TrafficHistory()
        ingest(&h, down: 0, at: day(1))
        ingest(&h, down: 20, at: day(1))
        let later = try XCTUnwrap(calendar.date(byAdding: .day, value: TrafficHistory.retentionDays, to: day(1)))
        ingest(&h, down: 30, conns: [
            .init(id: "a", bytes: .max, isProxy: false),
            .init(id: "b", bytes: .max, isProxy: false)
        ], at: later)
        XCTAssertEqual(h.days.count, 1)
        XCTAssertEqual(h.days.values.first?.direct, 10)
        ingest(&h, down: .max, up: .max, at: later)
        XCTAssertEqual(h.days.values.first?.download, 10)
    }

    func testRetentionDropsOldDays() {
        var h = TrafficHistory()
        var total: Int64 = 0
        ingest(&h, down: 0, at: day(1))
        let start = day(1)
        for offset in 0..<(TrafficHistory.retentionDays + 20) {
            total += 10
            let date = calendar.date(byAdding: .day, value: offset, to: start)!
            ingest(&h, down: total, at: date)
        }
        XCTAssertLessThanOrEqual(h.days.count, TrafficHistory.retentionDays)
        XCTAssertTrue(h.isValid)
    }

    func testStoreRoundTripAndCorruptFile() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("traffic-history-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = TrafficHistoryStore(fileURL: dir.appendingPathComponent("traffic-history.json"))
        XCTAssertTrue(store.load().isEmpty)

        var h = TrafficHistory()
        ingest(&h, down: 0, at: day(1))
        ingest(&h, down: 1_234, at: day(1))
        try store.save(h)
        let mode = try FileManager.default.attributesOfItem(atPath: store.fileURL.path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
        XCTAssertEqual(store.load(), h)

        let json = String(decoding: try Data(contentsOf: store.fileURL), as: UTF8.self)
        XCTAssertFalse(json.contains("http"), "no addresses are stored")

        try Data("{\"version\":1,\"days\":{\"bad\":{}}}".utf8).write(to: store.fileURL)
        XCTAssertTrue(store.load().isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: store.fileURL.path + ".corrupt"))
    }
}
