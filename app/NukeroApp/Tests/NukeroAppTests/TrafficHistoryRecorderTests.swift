import XCTest
@testable import NukeroApp

final class TrafficHistoryRecorderTests: XCTestCase {
    private func seededStore() throws -> TrafficHistoryStore {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        addTeardownBlock { try FileManager.default.removeItem(at: dir) }
        let store = TrafficHistoryStore(fileURL: dir.appendingPathComponent("history.json"))
        var history = TrafficHistory()
        for bytes: Int64 in [100, 200] {
            _ = history.ingest(pid: 8, downloadTotal: bytes, uploadTotal: 0, connections: [], serverId: "a", at: Date())
        }
        try store.save(history)
        return store
    }

    @MainActor func testClearThenImmediateQuit() async throws {
        let store = try seededStore()
        let recorder = TrafficHistoryRecorder(store: store)
        recorder.clear()
        try await recorder.flush()
        XCTAssertTrue(store.load().isEmpty)
    }
    @MainActor func testDisableDuringLoadForgetsCursorButKeepsTotals() async throws {
        let store = try seededStore()
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defer { defaults.removeObject(forKey: TrafficHistoryRecorder.enabledKey) }
        let recorder = TrafficHistoryRecorder(storage: store, defaults: defaults)
        recorder.setEnabled(false)
        try await recorder.flush()
        XCTAssertNil(store.load().cursor)
        XCTAssertFalse(store.load().isEmpty)
    }

    private final class ControlledStore: TrafficHistoryStorage, @unchecked Sendable {
        let store: TrafficHistoryStore
        let started = XCTestExpectation(description: "save started")
        let resume = DispatchSemaphore(value: 0)
        let blocked = DispatchSemaphore(value: 1)
        private var first = true // only accessed by TrafficHistoryIO
        init(_ store: TrafficHistoryStore) { self.store = store }
        func load() -> TrafficHistory { store.load() }
        func save(_ history: TrafficHistory) throws {
            if first {
                first = false
                started.fulfill()
                guard resume.wait(timeout: .now() + 5) == .success else { throw CocoaError(.fileWriteUnknown) }
            }
            guard blocked.wait(timeout: .now()) == .success else { throw CocoaError(.fileWriteNoPermission) }
            defer { blocked.signal() }
            try store.save(history)
        }
    }

    @MainActor func testClearDuringWriteAndRetryAfterFailure() async throws {
        let store = try seededStore()
        let controlled = ControlledStore(store)
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defer { defaults.removeObject(forKey: TrafficHistoryRecorder.enabledKey) }
        let recorder = TrafficHistoryRecorder(storage: controlled, defaults: defaults)
        try await recorder.flush()
        recorder.setEnabled(false)
        await fulfillment(of: [controlled.started], timeout: 3)
        recorder.clear()
        controlled.resume.signal()
        try await recorder.flush()
        XCTAssertTrue(store.load().isEmpty)
        try store.save(seededStore().load())
        XCTAssertEqual(controlled.blocked.wait(timeout: .now()), .success)
        recorder.clear()
        do {
            try await recorder.flush()
            XCTFail("write error should be reported")
        } catch { XCTAssertEqual((error as NSError).code, CocoaError.fileWriteNoPermission.rawValue) }
        XCTAssertFalse(store.load().isEmpty)
        controlled.blocked.signal()
        try await recorder.flush()
        XCTAssertTrue(store.load().isEmpty)
    }

    @MainActor func testReEnableResumesWithoutAnotherStatusPoll() async throws {
        let defaults = UserDefaults(suiteName: UUID().uuidString)!
        defer { defaults.removeObject(forKey: TrafficHistoryRecorder.enabledKey) }
        defaults.set(false, forKey: TrafficHistoryRecorder.enabledKey)
        let requested = expectation(description: "snapshot after re-enabling history")
        let recorder = TrafficHistoryRecorder(storage: try seededStore(), defaults: defaults) {
            requested.fulfill()
            return nil
        }
        recorder.statusDidChange(protectionActive: true, singboxPid: 8, serverId: "a")
        try await recorder.flush()
        recorder.setEnabled(true)
        await fulfillment(of: [requested], timeout: 2)
        recorder.statusDidChange(protectionActive: false, singboxPid: nil, serverId: nil)
        try await recorder.flush()
    }

    @MainActor func testPIDChangeRejectsLateSnapshot() async throws {
        let store = try seededStore()
        let first = expectation(description: "first request")
        let second = expectation(description: "second request")
        let resumed = expectation(description: "old response")
        var pending: CheckedContinuation<ClashConnectionSnapshot?, Never>?
        var count = 0
        let recorder = TrafficHistoryRecorder(storage: store, defaults: UserDefaults(suiteName: UUID().uuidString)!) {
            count += 1
            if count > 1 { second.fulfill(); return nil }
            let snapshot = await withCheckedContinuation { pending = $0; first.fulfill() }
            resumed.fulfill()
            return snapshot
        }
        recorder.statusDidChange(protectionActive: true, singboxPid: 8, serverId: "a")
        await fulfillment(of: [first], timeout: 3)
        recorder.statusDidChange(protectionActive: true, singboxPid: 9, serverId: "b")
        await fulfillment(of: [second], timeout: 3)
        pending?.resume(returning: ClashConnectionSnapshot(downloadTotal: 900))
        await fulfillment(of: [resumed], timeout: 3)
        try await recorder.flush()
        XCTAssertEqual(store.load().cursor?.pid, 8)
        recorder.statusDidChange(protectionActive: false, singboxPid: nil, serverId: nil)
        try await recorder.flush()
    }
}
