import BypassProbeCore
import CoreRuntime
import Foundation
import NukeroSchema
import XCTest

private struct WorkerStub: CommandRunner {
    let workerJSON: String
    func run(_ path: String, _ args: [String], timeout: TimeInterval) -> CommandOutput {
        if (path as NSString).lastPathComponent == "netstat" {
            return CommandOutput(status: 0, stdout: "default 192.0.2.1 UGScg en0\n")
        }
        return CommandOutput(status: 0, stdout: workerJSON)
    }
    func run(_ path: String, _ args: [String], stdin: Data?, timeout: TimeInterval) -> CommandOutput {
        run(path, args, timeout: timeout)
    }
}

final class PhysicalEgressIPTests: XCTestCase {
    func testNameIsResolvedByTheBoundDirectResolverNotTheSystemOne() {
        var asked: (host: String, ifIndex: UInt32?)?
        let r = PhysicalEgressIPFetcher.fetch(interfaceName: "lo0", timeout: 1.0, resolve: { host, ifIndex in
            asked = (host, ifIndex)
            return []
        })
        XCTAssertEqual(asked?.host, "api.ipify.org")
        XCTAssertGreaterThan(asked?.ifIndex ?? 0, 0)
        XCTAssertEqual(r, .failure(.dns))
    }

    func testResolverAnswerThatIsNotIPv4IsADNSFailure() {
        let r = PhysicalEgressIPFetcher.fetch(interfaceName: "lo0", timeout: 1.0, resolve: { _, _ in ["not-an-ip", "::1"] })
        XCTAssertEqual(r, .failure(.dns))
    }

    func testMissingInterfaceNeverStartsDNS() {
        let result = PhysicalEgressIPFetcher.fetch(interfaceName: "", resolve: { _, _ in
            XCTFail("Unexpected unbound DNS request")
            return []
        })
        XCTAssertEqual(result, .failure(.interface))
    }

    func testWorkerRejectsMissingInterfaceWithInterfaceStage() {
        let resp = ProbeWorker.execute(requestJSON: #"{"op":"physicalEgressIP","iface":"utun99"}"#)
        XCTAssertEqual(resp["ok"]?.boolValue, false)
        XCTAssertEqual(resp["stage"]?.stringValue, "interface")
    }

    func testClientPropagatesStageWithoutAddresses() {
        for stage in ["dns", "connect", "tls", "http", "parse"] {
            let client = BypassProbeClient(runner: WorkerStub(workerJSON: #"{"ok":false,"stage":"\#(stage)","error":"x"}"#))
            switch client.fetchPhysicalEgressIP() {
            case .failure(let f):
                XCTAssertEqual(f.rawValue, stage)
                XCTAssertFalse(f.description.contains("203.0.113"))
            case .success: XCTFail("expected failure")
            }
        }
        let ok = BypassProbeClient(runner: WorkerStub(workerJSON: #"{"ok":true,"ip":"203.0.113.7"}"#))
        XCTAssertEqual(ok.fetchPhysicalEgressIP(), .success("203.0.113.7"))
        let garbage = BypassProbeClient(runner: WorkerStub(workerJSON: "not json"))
        XCTAssertEqual(garbage.fetchPhysicalEgressIP(), .failure(.worker))
    }

    func testHTTPAndParseStagesAreDistinguished() {
        for line in ["HTTP/1.1 503 Not 200", "HTTP/1.1 2000", "HTTP/1.X 200 OK"] {
            XCTAssertEqual(PhysicalEgressIPFetcher.interpret(line + "\r\n\r\n203.0.113.7"), .failure(.http))
        }
        XCTAssertEqual(PhysicalEgressIPFetcher.interpret("HTTP/1.0 200 OK\r\n\r\n203.0.113.7\0x"), .failure(.parse))
        XCTAssertEqual(PhysicalEgressIPFetcher.interpret("HTTP/1.1 503 Service Unavailable\r\n\r\nbusy"), .failure(.http))
        XCTAssertEqual(PhysicalEgressIPFetcher.interpret("HTTP/1.1 200 OK\r\n\r\n<html>"), .failure(.parse))
        XCTAssertEqual(PhysicalEgressIPFetcher.interpret(""), .failure(.http))
        XCTAssertEqual(PhysicalEgressIPFetcher.interpret("HTTP/1.1 200 OK\r\n\r\n203.0.113.7"), .success("203.0.113.7"))
    }
}
