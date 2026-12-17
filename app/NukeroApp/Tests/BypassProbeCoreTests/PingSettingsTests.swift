import BypassProbeCore
import CoreRuntime
import Foundation
import NukeroSchema
import XCTest

private final class RequestCapture: CommandRunner, @unchecked Sendable {
    private let lock = NSLock()
    private(set) var workerRequest: [String: JSONValue]?
    private(set) var workerTimeout: TimeInterval?

    func run(_ path: String, _ args: [String], timeout: TimeInterval) -> CommandOutput {
        CommandOutput(status: 1, stdout: "", stderr: "")
    }

    func run(_ path: String, _ args: [String], stdin: Data?, timeout: TimeInterval) -> CommandOutput {
        lock.lock()
        if let stdin, let obj = try? JSONValue.parse(data: stdin).objectValue, obj["op"]?.stringValue == "probeServers" {
            workerRequest = obj
            workerTimeout = timeout
        }
        lock.unlock()
        return CommandOutput(status: 0, stdout: #"{"ok":true,"results":[]}"#, stderr: "")
    }
}

final class PingSettingsTests: XCTestCase {
    func testBudgetConstantsMirrorTheProber() {
        XCTAssertEqual(PingSettings.urlTestBatchSize, XrayURLProber.batchSize)
        XCTAssertEqual(PingSettings.xrayStartupWait, XrayURLProber.startupWaitTimeout)
        XCTAssertEqual(PingSettings.coldAttempts, XrayURLProber.coldAttempts)
        XCTAssertEqual(PingSettings.warmProbeTimeout, XrayURLProber.warmProbeTimeout)
        for t in [4.0, 5.0, 15.0] {
            XCTAssertEqual(PingSettings.worstCaseProbe(timeout: t), XrayURLProber.worstCaseProbeDuration(timeout: t))
        }
        XCTAssertEqual(PingProbeTarget.gstatic.url, XrayURLProber.defaultProbeURL)
    }

    func testAppWaitsLongerThanTheWorkerForEveryChoice() {
        for t in PingSettings.timeoutRange {
            for count in [0, 1, 16, 17, 40, 200] {
                let s = PingSettings(target: .cloudflare, timeoutSec: t)
                XCTAssertGreaterThan(
                    s.cliTimeout(serverCount: count),
                    PingSettings.workerBudget(urlTestTimeout: TimeInterval(t), xrayServers: count) + 5,
                    "t=\(t) count=\(count)"
                )
            }
        }
    }

    func testStrictParsingRefusesAnythingOutsideTheClosedList() throws {
        let ok = try PingSettings.parseStrict(Data(#"{"target":"cloudflare","timeoutSec":15}"#.utf8))
        XCTAssertEqual(ok, PingSettings(target: .cloudflare, timeoutSec: 15))
        for bad in [
            #"{"target":"https://evil.example.com/generate_204","timeoutSec":5}"#,
            #"{"target":"gstatic","timeoutSec":4}"#,
            #"{"target":"gstatic","timeoutSec":16}"#,
            #"{"target":"gstatic","timeoutSec":5,"url":"x"}"#,
            #"{"target":"gstatic"}"#,
            #"[1]"#,
        ] {
            XCTAssertThrowsError(try PingSettings.parseStrict(Data(bad.utf8)), bad)
        }
    }

    func testClientSendsChosenTargetAndScalesItsTimeout() {
        let capture = RequestCapture()
        let client = BypassProbeClient(runner: capture)
        let servers: [[String: JSONValue]] = (0..<20).map { i in
            ["id": .string("s\(i)"), "host": .string("203.0.113.\(i + 1)"), "port": .int(443),
             "xrayProbeOutbounds": .array([.object(["protocol": .string("vless")])])]
        }
        _ = client.pingServersViaGID890(servers: servers, timeout: 2.0, settings: PingSettings(target: .cloudflare, timeoutSec: 15))
        XCTAssertEqual(capture.workerRequest?["probeURL"]?.stringValue, PingProbeTarget.cloudflare.url)
        XCTAssertEqual(capture.workerRequest?["urlTestTimeout"]?.doubleValue, 15)
        XCTAssertEqual(capture.workerTimeout, PingSettings.workerBudget(urlTestTimeout: 15, xrayServers: 20))

        _ = client.pingServersViaGID890(servers: servers, timeout: 2.0)
        XCTAssertEqual(capture.workerRequest?["probeURL"]?.stringValue, XrayURLProber.defaultProbeURL)
        XCTAssertEqual(capture.workerRequest?["urlTestTimeout"]?.doubleValue, XrayURLProber.defaultProbeTimeout)
    }

    func testWorkerAcceptsOnlyListedTargetsAndBoundedTimeouts() {
        let evil = ProbeWorker.urlTestParameters(from: [
            "probeURL": .string("http://169.254.169.254/latest/meta-data"),
            "urlTestTimeout": .double(3600),
        ])
        XCTAssertEqual(evil.url, XrayURLProber.defaultProbeURL)
        XCTAssertEqual(evil.timeout, 15)
        let listed = ProbeWorker.urlTestParameters(from: ["probeURL": .string(PingProbeTarget.cloudflare.url), "urlTestTimeout": .double(0)])
        XCTAssertEqual(listed.url, PingProbeTarget.cloudflare.url)
        XCTAssertEqual(listed.timeout, 1)
        XCTAssertEqual(ProbeWorker.urlTestParameters(from: [:]).timeout, XrayURLProber.defaultProbeTimeout)
    }
}
