import NukeroSchema
import XCTest
@testable import NukeroApp

final class FailoverPreviewTests: XCTestCase {
    private func server(_ id: String, _ proto: String) -> ServerProfile {
        ServerProfile(id: id, name: id, protocol: proto, host: "203.0.113.\(id.count)", port: 443, transport: "tcp", security: "reality")
    }

    private func ping(_ id: String, _ ms: Int?, reachable: Bool = true) -> ServerPingResult {
        ServerPingResult(id: id, name: id, host: "example.com", ip: nil, port: 443, latencyMs: ms, reachable: reachable, error: nil)
    }

    func testOtherEngineFirstThenLatency() {
        let servers = [server("awg-main", "amneziawg"), server("awg-2", "amneziawg"), server("nl", "vless"), server("fi", "vless")]
        let latencies = ["awg-2": ping("awg-2", 10), "nl": ping("nl", 31), "fi": ping("fi", 58)]
        let ranked = FailoverPreview.ranked(servers: servers, activeId: "awg-main", latencies: latencies)
        XCTAssertEqual(ranked.map(\.id), ["nl", "fi", "awg-2"])
    }

    func testUnreachableAndExcludedAreSkipped() {
        let servers = [server("a", "vless"), server("b", "vless"), server("c", "vless")]
        let latencies = ["b": ping("b", 20, reachable: false), "c": ping("c", 90)]
        XCTAssertEqual(FailoverPreview.next(servers: servers, activeId: "a", latencies: latencies)?.id, "c")
        XCTAssertNil(FailoverPreview.next(servers: servers, activeId: "a", latencies: latencies, excluded: ["c"]))
    }

    func testOwnerOrderComesFirstThenAutomaticRule() {
        let servers = [server("awg-main", "amneziawg"), server("awg-2", "amneziawg"), server("nl", "vless"), server("fi", "vless")]
        let latencies = ["awg-2": ping("awg-2", 10), "nl": ping("nl", 31), "fi": ping("fi", 58)]
        let ranked = FailoverPreview.ranked(servers: servers, activeId: "awg-main", latencies: latencies, order: ["awg-2", "gone"])
        XCTAssertEqual(ranked.map(\.id), ["awg-2", "nl", "fi"])
    }

    func testDisplayOrderKeepsExcludedAndUnreachable() {
        let servers = [server("a", "vless"), server("b", "vless"), server("c", "vless")]
        let latencies = ["b": ping("b", 20, reachable: false), "c": ping("c", 90)]
        let shown = FailoverPreview.displayOrder(servers: servers, activeId: "a", latencies: latencies)
        XCTAssertEqual(shown.map(\.id), ["c", "b"])
        XCTAssertEqual(FailoverPreview.next(servers: servers, activeId: "a", latencies: latencies, order: ["b", "c"])?.id, "c")
    }
}
