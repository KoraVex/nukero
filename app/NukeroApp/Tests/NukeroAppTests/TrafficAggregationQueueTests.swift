import XCTest
@testable import NukeroApp

final class TrafficAggregationQueueTests: XCTestCase {
    @MainActor func testRapidFiltersKeepOnlyNewestRequest() async {
        let queue = TrafficAggregationQueue()
        let started = expectation(description: "busy worker")
        let finished = expectation(description: "latest filter")
        let resume = DispatchSemaphore(value: 0)
        queue.submit {
            started.fulfill()
            return resume.wait(timeout: .now() + 5)
        } apply: { _ in XCTFail("stale aggregation was published") }
        await fulfillment(of: [started], timeout: 3)
        let connections = (0..<10_000).map {
            ClashConnection(id: String($0), metadata: ClashMetadata(host: "host\($0).example.com"),
                            upload: 1, download: 1, start: "")
        }
        for index in 1...100 {
            queue.submit {
                if index != 100 { XCTFail("intermediate query executed") }
                return TrafficAggregator.aggregate(connections: connections, filter: .all,
                                                   searchQuery: "host\(index).").filtered.count
            } apply: { count in
                XCTAssertEqual(count, 1)
                finished.fulfill()
            }
        }
        resume.signal()
        await fulfillment(of: [finished], timeout: 10)
    }
}
