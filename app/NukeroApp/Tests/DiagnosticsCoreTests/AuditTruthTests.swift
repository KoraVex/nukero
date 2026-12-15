import CoreRuntime
@testable import DiagnosticsCore
import Foundation
import SandboxCore
import StateCore
import SysNetCore
import NukeroSchema
import XCTest

/// Stage 2: "no data" is never "blocked" / "hidden"; without a reference IP the egress checks are UNKNOWN.
final class AuditTruthTests: XCTestCase {
    private let proxy = ActiveProxyEndpoint()
    private let ref = "203.0.113.5"
    private var tmp: URL!
    private var paths: NukeroPaths!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("audit-truth-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
        paths = NukeroPaths.under(root: tmp.path)
    }
    override func tearDownWithError() throws { try? FileManager.default.removeItem(at: tmp) }

    private func out(_ stdout: String, status: Int32 = 0, timedOut: Bool = false) -> CommandOutput {
        CommandOutput(status: status, stdout: stdout, stderr: "", timedOut: timedOut)
    }
    private func mirrors(_ f: String?, _ m: String?) -> CommandOutput {
        func j(_ v: String?) -> String { v.map { "\"\($0)\"" } ?? "null" }
        return out(#"{"foreign":\#(j(f)),"mirror":\#(j(m))}"#)
    }
    private func c11(_ res: CommandOutput, reference: String?) -> (String, AuditStatus, String) {
        AuditRunner.check11DualMirrorEgress(
            helperExists: true, proxy: proxy, referenceIP: reference, paths: paths,
            portChecker: { _, _, _ in true }, runInHelper: { _, _ in res })
    }

    // MARK: probe verdicts

    func testVerdictParsing() {
        XCTAssertEqual(AuditRunner.verdict(out("NUKERO_PROBE=noreply\n", status: 1)), .noReply)
        XCTAssertEqual(AuditRunner.verdict(out("NUKERO_PROBE=reached\n")), .reached)
        if case .notSent = AuditRunner.verdict(out("NUKERO_PROBE=notsent\n", status: 3)) {} else { XCTFail("notsent") }
        if case .notSent = AuditRunner.verdict(out("NUKERO_PROBE=noroute\n", status: 4)) {} else { XCTFail("noroute") }
        // sudo/helper failure also exits 1 but prints no marker: never "blocked"
        if case .measurementError = AuditRunner.verdict(out("", status: 1)) {} else { XCTFail("no marker") }
        if case .measurementError = AuditRunner.verdict(out("NUKERO_PROBE=noreply\n", status: 1, timedOut: true)) {} else { XCTFail("timeout") }
    }

    func testDirectBypassChecksDistinguishNotSentFromNoReply() {
        let pf = PFStatus(anchorLoaded: true)
        let cases: [(CommandOutput, AuditStatus)] = [
            (out("NUKERO_PROBE=noreply\n", status: 1), .pass),
            (out("NUKERO_PROBE=reached\n"), .fail),
            (out("NUKERO_PROBE=notsent\n", status: 3), .unknown),
            (out("", status: 1), .unknown),
            (out("", status: 1, timedOut: true), .unknown),
        ]
        for (res, expected) in cases {
            XCTAssertEqual(AuditRunner.check06DirectIPv4(helperExists: true, pfInfo: pf, runInHelper: { _, _ in res }).1, expected)
            XCTAssertEqual(AuditRunner.check07DirectIPv6(helperExists: true, pfInfo: pf, runInHelper: { _, _ in res }).1, expected)
            XCTAssertEqual(AuditRunner.check08DirectUDPDNS(helperExists: true, pfInfo: pf, runInHelper: { _, _ in res }).1, expected)
            XCTAssertEqual(AuditRunner.check03HappDecoupling(helperExists: true, pfInfo: pf, runInHelper: { _, _ in res }).1, expected)
        }
    }

    func testCheck7WithoutIPv6RouteExplainsWhatWasAndWasNotProven() {
        let pf = PFStatus(anchorLoaded: true)
        let r = AuditRunner.check07DirectIPv6(
            helperExists: true, pfInfo: pf,
            runInHelper: { _, _ in CommandOutput(status: 4, stdout: "NUKERO_PROBE=noroute\n") })
        XCTAssertEqual(r.1, .unknown)
        XCTAssertEqual(r.2, AuditRunner.ipv6UnavailableDetails)
        XCTAssertTrue(r.2.lowercased().contains("no ipv6"))
        XCTAssertTrue(r.2.lowercased().contains("not verified"))
        // other checks keep the generic wording
        let r6 = AuditRunner.check06DirectIPv4(
            helperExists: true, pfInfo: pf,
            runInHelper: { _, _ in CommandOutput(status: 4, stdout: "NUKERO_PROBE=noroute\n") })
        XCTAssertNotEqual(r6.2, AuditRunner.ipv6UnavailableDetails)
    }

    func testCheck12ReportsLanBarrierEvenWithoutReference() {
        let r = c12(tunIP: "198.51.100.20", reference: nil, gateway: "192.168.1.1", lan: lanBlocked)
        XCTAssertEqual(r.1, .unknown)
        XCTAssertTrue(r.2.contains("LAN DNS barrier: BLOCKED"), r.2)
        let bad = c12(tunIP: "198.51.100.20", reference: nil, gateway: "192.168.1.1",
                      lan: CommandOutput(status: 0, stdout: "NUKERO_PROBE=reached\n"))
        XCTAssertEqual(bad.1, .fail)
        XCTAssertTrue(bad.2.contains("LAN DNS barrier: FAILED"), bad.2)
    }

    func testReportItemCarriesLocalizationKeyForIPv6Note() throws {
        let item = AuditTestItem(id: 7, name: "7", passed: false, status: .unknown,
                                 details: AuditRunner.ipv6UnavailableDetails, detailsKey: "ipv6-unavailable")
        let data = try JSONEncoder().encode(item)
        XCTAssertEqual(try JSONDecoder().decode(AuditTestItem.self, from: data).detailsKey, "ipv6-unavailable")
        // old payloads without the key still decode
        let legacy = #"{"id":1,"name":"a","passed":true,"status":"pass","details":"d"}"#
        XCTAssertNil(try JSONDecoder().decode(AuditTestItem.self, from: Data(legacy.utf8)).detailsKey)
    }

    func testAuditProbeOutcomeMarkers() {
        // Unroutable literal on an invalid port is "not sent", never "no reply".
        XCTAssertEqual(AuditProbe.tcpProbe(host: "127.0.0.1", port: 0, timeoutMs: 100), .notSent)
        XCTAssertEqual(AuditProbe.udpDNSProbe(ip: "not-an-ip", port: 53, timeoutMs: 100), .notSent)
        XCTAssertEqual(AuditProbe.combine([.noReply, .reached]), .reached)
        XCTAssertEqual(AuditProbe.combine([.noReply, .noReply]), .noReply)
        XCTAssertEqual(AuditProbe.combine([.noReply, .notSent]), .notSent)
    }

    // MARK: check 11

    func testCheck11NoReferenceIsUnknown() {
        let r = c11(mirrors("198.51.100.20", "198.51.100.20"), reference: nil)
        XCTAssertEqual(r.1, .unknown)
        XCTAssertFalse(r.2.lowercased().contains("hidden"))
    }

    func testCheck11InvalidOrEmptyResponseIsUnknown() {
        XCTAssertEqual(c11(mirrors(nil, nil), reference: ref).1, .unknown)
        XCTAssertEqual(c11(mirrors("<html>", "not an ip"), reference: ref).1, .unknown)
        XCTAssertEqual(c11(out("garbage"), reference: ref).1, .unknown)
    }

    func testCheck11TimeoutAndHelperFailureAreUnknown() {
        XCTAssertEqual(c11(out("", status: 1, timedOut: true), reference: ref).1, .unknown)
        let r = c11(out("", status: 127), reference: ref)
        XCTAssertEqual(r.1, .unknown)
        XCTAssertTrue(r.2.lowercased().contains("measurement"))
    }

    func testCheck11MatchOnAnyMirrorIsFail() {
        XCTAssertEqual(c11(mirrors("198.51.100.20", ref), reference: ref).1, .fail)
        XCTAssertEqual(c11(mirrors(ref, nil), reference: ref).1, .fail)
    }

    func testCheck11DifferentPoolAddressesPassWithPoolNote() {
        let r = c11(mirrors("198.51.100.20", "198.51.100.21"), reference: ref)
        XCTAssertEqual(r.1, .pass)
        XCTAssertTrue(r.2.lowercased().contains("pool"))
        XCTAssertEqual(c11(mirrors("198.51.100.20", "198.51.100.20"), reference: ref).1, .pass)
    }

    // MARK: check 12

    private func c12(tunIP: String?, reference: String?, gateway: String?, lan: CommandOutput) -> (String, AuditStatus, String) {
        let runner = StubRunner { path, args in
            let base = (path as NSString).lastPathComponent
            if base == "ifconfig" { return CommandOutput(status: 0, stdout: "utun99: flags=8051\n\tinet 172.19.0.1 --> 172.19.0.2\n") }
            if base == "curl" {
                guard let tunIP else { return CommandOutput(status: 28, stdout: "") }
                return CommandOutput(status: 0, stdout: #"{"ip":"\#(tunIP)"}"#)
            }
            if base == "ipconfig", let gateway { return CommandOutput(status: 0, stdout: gateway + "\n") }
            if base == "netstat" { return CommandOutput(status: 0, stdout: "default 192.0.2.1 UGScg en0\n") }
            return CommandOutput(status: 1, stdout: "")
        }
        return AuditRunner.check12TransparentTUN(
            helperExists: true, pfInfo: PFStatus(anchorLoaded: true), referenceIP: reference,
            runner: runner, runOutsideGIDs: { _, _ in lan })
    }

    private let lanBlocked = CommandOutput(status: 1, stdout: "NUKERO_PROBE=noreply\n")

    func testCheck12PassOnlyWithReferenceAndBlockedLan() {
        XCTAssertEqual(c12(tunIP: "198.51.100.20", reference: ref, gateway: "192.168.1.1", lan: lanBlocked).1, .pass)
        XCTAssertEqual(c12(tunIP: "198.51.100.20", reference: nil, gateway: "192.168.1.1", lan: lanBlocked).1, .unknown)
    }

    func testCheck12FailCases() {
        XCTAssertEqual(c12(tunIP: ref, reference: ref, gateway: "192.168.1.1", lan: lanBlocked).1, .fail)
        let reached = CommandOutput(status: 0, stdout: "NUKERO_PROBE=reached\n")
        XCTAssertEqual(c12(tunIP: "198.51.100.20", reference: ref, gateway: "192.168.1.1", lan: reached).1, .fail)
    }

    func testCheck12NoGatewayOrNoAnswerIsUnknown() {
        // No gateway of the physical interface: never fall back to a fixed 192.168.1.1.
        var called = false
        let runner = StubRunner { path, _ in
            let base = (path as NSString).lastPathComponent
            if base == "ifconfig" { return CommandOutput(status: 0, stdout: "utun99: flags=8051\n\tinet 172.19.0.1 --> 172.19.0.2\n") }
            if base == "curl" { return CommandOutput(status: 0, stdout: #"{"ip":"198.51.100.20"}"#) }
            return CommandOutput(status: 1, stdout: "")
        }
        let r = AuditRunner.check12TransparentTUN(
            helperExists: true, pfInfo: PFStatus(anchorLoaded: true), referenceIP: ref,
            runner: runner, runOutsideGIDs: { _, _ in called = true; return self.lanBlocked })
        XCTAssertEqual(r.1, .unknown)
        XCTAssertFalse(called, "LAN probe must not run against an invented address")
        XCTAssertEqual(c12(tunIP: nil, reference: ref, gateway: "192.168.1.1", lan: lanBlocked).1, .unknown)
    }

    // MARK: run(): no automatic outside request

    func testRunNeverQueriesPhysicalIPAutomatically() throws {
        try AtomicFile.writeText("#!/bin/sh\n", to: paths.execHelperPath, mode: 0o755)
        var sawIpinfoOrInterfaceCurl = false
        let runner = StubRunner { path, args in
            if (path as NSString).lastPathComponent == "curl",
               args.contains("https://ipinfo.io/json") || args.contains("--interface") {
                sawIpinfoOrInterfaceCurl = true
            }
            return CommandOutput(status: 1, stdout: "")
        }
        let outcome = AuditRunner.run(
            paths: paths, runner: runner, isRoot: true, env: [:], probeBinaryPath: "/usr/local/bin/nukero",
            portChecker: { _, _, _ in true }, socks5Checker: { _, _ in (true, nil) },
            currentGroups: { [20] }, referenceIP: { nil })
        XCTAssertFalse(sawIpinfoOrInterfaceCurl)
        XCTAssertFalse(outcome.report.passed)
    }
}

private struct StubRunner: CommandRunner {
    let handler: @Sendable (String, [String]) -> CommandOutput
    init(_ handler: @escaping @Sendable (String, [String]) -> CommandOutput) { self.handler = handler }
    func run(_ path: String, _ args: [String], timeout: TimeInterval) -> CommandOutput { handler(path, args) }
}
