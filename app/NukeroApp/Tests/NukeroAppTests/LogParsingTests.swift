import XCTest
import NukeroSchema
@testable import NukeroApp

final class LogParsingTests: XCTestCase {
    func testSingboxLineParsesZoneLevelAndDropsConnectionId() throws {
        let raw = "+0300 2026-12-16 22:28:31 \u{1B}[31mERROR\u{1B}[0m [\u{1B}[38;5;194m309266866\u{1B}[0m 2ms] dns: exchange failed for example.com. IN A: i/o"
        let log = LogParser.parse(raw)
        let entry = try XCTUnwrap(log.entries.first)
        XCTAssertEqual(entry.level, .error)
        XCTAssertEqual(entry.message, "dns: exchange failed for example.com. IN A: i/o")
        XCTAssertEqual(entry.hint, .dnsFailed)
        // 22:28:31 at +03:00 is 19:28:31 UTC.
        XCTAssertEqual(entry.date, ISO8601DateFormatter().date(from: "2026-12-16T19:28:31Z"))
    }

    func testClosedConnectionsAreNotErrors() throws {
        let raw = "+0300 2026-12-17 02:20:01 ERROR [3931998744 30.78s] connection: connection download closed: close tcp 172.19.0.1:53911->203.0.113.9:443: endpoint is not connected"
        let entry = try XCTUnwrap(LogParser.parse(raw).entries.first)
        XCTAssertEqual(entry.level, .info)
        XCTAssertEqual(entry.hint, .connectionClosed)
    }

    func testEngineRefusedRunFoldsAcrossDifferentTargets() {
        let raw = """
        +0300 2026-12-16 22:28:31 ERROR [1 2ms] connection: open connection to 203.0.113.1:443 using outbound/socks[xray-upstream]: dial tcp 127.0.0.1:18088: connection refused
        +0300 2026-12-16 22:28:32 ERROR [2 1ms] connection: open connection to 203.0.113.2:443 using outbound/socks[xray-upstream]: dial tcp 127.0.0.1:18088: connection refused
        +0300 2026-12-16 22:28:33 WARN [3 0ms] router: something else
        """
        let log = LogParser.parse(raw)
        XCTAssertEqual(log.entries.count, 2)
        XCTAssertEqual(log.entries[0].repeatCount, 2)
        XCTAssertEqual(log.entries[0].hint, .engineUnavailable)
        XCTAssertEqual(log.errorCount, 2)
        XCTAssertEqual(log.warningCount, 1)
        XCTAssertEqual(log.lineCount, 3)
        XCTAssertNotEqual(log.entries[0].firstDate, log.entries[0].date)
    }

    func testAmneziaWGRepeatsFoldIntoOneWarning() {
        let raw = (0..<150).map { "2026/12/16 05:\(String(format: "%02d", $0 % 60)):29 awg: socket rebound (handshake-unanswered)" }
            .joined(separator: "\n")
        let log = LogParser.parse(raw)
        XCTAssertEqual(log.entries.count, 1)
        XCTAssertEqual(log.entries[0].repeatCount, 150)
        XCTAssertEqual(log.entries[0].level, .warning)
        XCTAssertEqual(log.entries[0].hint, .awgRebind)
    }

    func testXrayLevelsAndFailedStart() {
        let raw = """
        Xray 26.11.9 (Xray, Penetrates Everything.)
        2026/12/16 19:35:37.606019 [Info] infra/conf/serial: Reading config
        Failed to start: main: failed to create server > open /var/log/example.log: permission denied
        2026/12/16 19:35:37.609709 [Warning] core: Xray 26.11.9 started
        """
        let entries = LogParser.parse(raw).entries
        XCTAssertEqual(entries.map(\.level), [.info, .info, .error, .info], "Xray tags «started» as Warning; it is normal")
        XCTAssertNil(entries[0].date)
        XCTAssertEqual(entries[2].hint, .engineFailedStart)
    }

    func testNetwatchUTCAndFailoverIsNotAnError() throws {
        let raw = """
        [2026-12-15T21:28:52Z] Failover: monitoring the tunnel
        [2026-12-16T21:42:31Z] Running headless sync (wake)...
        """
        let entries = LogParser.parse(raw).entries
        XCTAssertEqual(entries[0].level, .info, "«Failover» must not match the word «fail»")
        XCTAssertEqual(entries[0].date, ISO8601DateFormatter().date(from: "2026-12-15T21:28:52Z"))
        XCTAssertEqual(entries[1].hint, .wake)
    }

    func testPfNoiseIsDimmed() {
        let raw = """
        No ALTQ support in kernel
        ALTQ related functions disabled
        [2026-12-17 00:32:55] Anchor 'nukero' has 60 active rules.
        """
        let entries = LogParser.parse(raw).entries
        XCTAssertEqual(entries.count, 2)
        XCTAssertEqual(entries[0].level, .debug)
        XCTAssertEqual(entries[0].repeatCount, 2)
        XCTAssertNotNil(entries[1].date)
    }

    func testBackendPlaceholdersBecomeUnavailable() {
        // `LogTailer` placeholders, written here without Cyrillic: one parenthesized line.
        XCTAssertEqual(LogParser.parse("(Log empty)").unavailableReason, "(Log empty)")
        XCTAssertEqual(LogParser.parse("(Not found: /var/log/x.log)").unavailableReason, "(Not found: /var/log/x.log)")
        XCTAssertNotNil(LogParser.parse("  ").unavailableReason)
        XCTAssertNil(LogParser.parse("(Log empty)\nreal line").unavailableReason)
        XCTAssertNil(LogParser.parse("[2026-12-17 00:00:01] (started)").unavailableReason)
    }

    func testVisibleIsNewestFirstAndCopyIsChronological() {
        let raw = """
        [2026-12-17 00:00:01] first
        [2026-12-17 00:00:02] second error failed
        [2026-12-17 00:00:03] third
        """
        let log = LogParser.parse(raw)
        let all = LogParser.visible(log, level: .all, query: "")
        XCTAssertEqual(all.map(\.message), ["third", "second error failed", "first"])
        XCTAssertEqual(LogParser.visible(log, level: .errors, query: "").map(\.message), ["second error failed"])
        XCTAssertEqual(LogParser.visible(log, level: .all, query: "THIRD").count, 1)
        XCTAssertEqual(LogParser.plainText(all), raw)
    }

    func testFilterSearchesInsideFoldedLines() {
        let raw = """
        2026/12/16 05:45:29 awg: socket rebound (handshake-unanswered)
        2026/12/16 05:47:29 awg: socket rebound (handshake-unanswered)
        """
        let log = LogParser.parse(raw)
        XCTAssertEqual(LogParser.visible(log, level: .all, query: "05:47").count, 1)
        XCTAssertEqual(LogParser.plainText(LogParser.visible(log, level: .warnings, query: "")), raw)
    }
}

final class AuditPresentationTests: XCTestCase {
    private func item(_ id: Int, _ status: AuditStatus, _ details: String = "ok", key: String? = nil) -> AuditTestItem {
        AuditTestItem(id: id, name: "\(id). Check", passed: status == .pass, status: status, details: details, detailsKey: key)
    }

    func testStatesFromBackendItems() {
        XCTAssertEqual(AuditCheckState(item(1, .pass)), .passed)
        XCTAssertEqual(AuditCheckState(item(7, .unknown, "no ipv6", key: "ipv6-unavailable")), .notApplicable)
        XCTAssertEqual(AuditCheckState(item(11, .unknown, "Exit address observed, but the provider (reference) IP is unknown")), .waitingForReference)
        XCTAssertEqual(AuditCheckState(item(12, .unknown, "egress: not compared, reference (provider) IP unknown")), .waitingForReference)
        XCTAssertEqual(AuditCheckState(item(6, .unknown, "SKIPPED (Helper or PF unavailable)")), .unknown)
        XCTAssertEqual(AuditCheckState(item(3, .fail)), .failed)
    }

    func testEveryCheckHasAGroupAndAPlainTitle() {
        var seen: [AuditGroup: Int] = [:]
        for id in 1...16 {
            seen[AuditGroup.of(id), default: 0] += 1
            XCTAssertNotEqual(AuditPresentation.title(for: item(id, .pass)), "\(id). Check")
            XCTAssertFalse(AuditPresentation.explanation(for: item(id, .pass)).isEmpty)
        }
        XCTAssertEqual(seen[.killSwitch], 4)
        XCTAssertEqual(seen[.dns], 2)
        XCTAssertEqual(seen[.isolation], 7)
        XCTAssertEqual(seen[.exit], 3)
        XCTAssertEqual(AuditPresentation.title(for: item(42, .pass)), "42. Check", "unknown ids keep the backend name")
    }

    func testVerdictIgnoresWaitingAndNotApplicable() {
        func report(_ items: [AuditTestItem]) -> AuditReport {
            AuditReport(passed: false, total: items.count,
                        passedCount: items.filter { $0.status == .pass }.count,
                        degradedCount: items.filter { $0.status == .degraded }.count,
                        unknownCount: items.filter { $0.status == .unknown }.count,
                        failedCount: items.filter { $0.status == .fail }.count, tests: items)
        }
        let clean = report([item(1, .pass), item(7, .unknown, "x", key: "ipv6-unavailable"), item(11, .unknown, "reference IP unknown")])
        XCTAssertEqual(AuditPresentation.verdict(for: clean), .clean)
        XCTAssertEqual(AuditPresentation.verdict(for: report([item(1, .pass), item(6, .unknown, "SKIPPED")])), .incomplete)
        XCTAssertEqual(AuditPresentation.verdict(for: report([item(1, .degraded)])), .warnings)
        XCTAssertEqual(AuditPresentation.verdict(for: report([item(1, .fail), item(2, .degraded)])), .problem)
    }
}

final class LogHintTests: XCTestCase {
    func testRealSingboxShapes() {
        XCTAssertEqual(LogParser.hint(for: "connection: connection download closed: close tcp 172.19.0.1:1->203.0.113.1:443: endpoint not connected"), .connectionClosed)
        XCTAssertEqual(LogParser.hint(for: "connection: open connection to 203.0.113.1:443 using outbound/socks[xray-upstream]: context canceled"), .connectionClosed)
        XCTAssertEqual(LogParser.hint(for: "connection: open connection to 203.0.113.1:443 using outbound/socks[xray-upstream]: socks5: request rejected, code=6"), .serverRejected)
        XCTAssertEqual(LogParser.hint(for: "connection: open connection to 203.0.113.1:443 using outbound/socks[xray-upstream]: dial tcp 127.0.0.1:18088: connect: connection refused"), .engineUnavailable)
        XCTAssertEqual(LogParser.parseLine("2026/12/16 19:35:37.609709 [Warning] core: Xray 26.11.9 started").level, .info)
    }
}

final class SupportReportANSITests: XCTestCase {
    func testSupportReportHasNoTerminalColourCodes() {
        let snap = DiagnosticsLogsSnapshot(
            generatedAt: "2026-12-17T00:00:00Z",
            logs: DiagnosticsLogsContent(singbox: "+0300 2026-12-16 22:28:31 \u{1B}[31mERROR\u{1B}[0m [\u{1B}[38;5;194m1\u{1B}[0m 2ms] dns: failed"),
            system: DiagnosticsSystemContent()
        )
        let report = DiagnosticsSupportReport.build(.init(
            appVersion: "1.5.0", macOSVersion: "test", architecture: "arm64", transportKind: "sudoCLI",
            generatedAt: snap.generatedAt, isProtectionActive: true, status: .initial, servers: [],
            auditReport: nil, logsSnapshot: snap
        ))
        XCTAssertFalse(report.contains("\u{1B}"))
        XCTAssertTrue(report.contains("ERROR [1 2ms] dns: failed"))
    }
}
