import Foundation
import XCTest
@testable import NukeroApp

/// ADR 0009: receiver pinning, sanitising, health ledger, rating policy, crash summaries, sending.
final class FeedbackTests: XCTestCase {
    private var calendar: Calendar = {
        var cal = Calendar(identifier: .gregorian)
        cal.timeZone = TimeZone(identifier: "UTC")!
        return cal
    }()
    private let t0 = Date(timeIntervalSince1970: 1_780_000_000)
    private let validURL = "https://script.google.com/macros/s/AKfycbx_TEST-0123456789abcdef/exec"

    private func days(_ n: Double) -> TimeInterval { n * 24 * 3600 }

    // MARK: Endpoint

    func testEndpointAcceptsOnlyAppsScriptExecURL() {
        XCTAssertNotNil(FeedbackEndpoint.validatedURL(validURL))
        let rejected = [
            "",
            "http://script.google.com/macros/s/AKfycbx_TEST-0123456789abcdef/exec",
            "https://script.google.com.evil.example/macros/s/AKfycbx_TEST-0123456789abcdef/exec",
            "https://evil.example/macros/s/AKfycbx_TEST-0123456789abcdef/exec",
            "https://script.google.com/macros/s/AKfycbx_TEST-0123456789abcdef/dev",
            "https://script.google.com/macros/s/AKfycbx_TEST-0123456789abcdef/exec?x=1",
            "https://user@script.google.com/macros/s/AKfycbx_TEST-0123456789abcdef/exec",
            "https://script.google.com:8443/macros/s/AKfycbx_TEST-0123456789abcdef/exec",
            "https://script.google.com/macros/s/short/exec",
            "https://script.google.com/macros/s/AKfycbx/../exec/exec"
        ]
        for raw in rejected {
            XCTAssertNil(FeedbackEndpoint.validatedURL(raw), raw)
        }
    }

    func testConfiguredEndpointIsEmptyOrValid() {
        let raw = FeedbackEndpoint.configuredURLString
        XCTAssertTrue(raw.isEmpty || FeedbackEndpoint.validatedURL(raw) != nil, "configured receiver must pass validation")
    }

    // MARK: Sanitising

    func testSanitizeRedactsSecretsAndHomePaths() {
        let text = "fail vless://11111111-2222-3333-4444-555555555555@example.com:443 at /Users/alice/Library/x"
        let clean = FeedbackText.sanitize(text, max: 1000)
        XCTAssertFalse(clean.contains("11111111-2222-3333-4444-555555555555"))
        XCTAssertFalse(clean.contains("alice"))
        XCTAssertTrue(clean.contains("~/Library/x"))
        XCTAssertEqual(FeedbackText.sanitize(String(repeating: "a", count: 50), max: 10).count, 10)
    }

    func testSanitizeMasksPublicIPsButKeepsLocalAndVersions() {
        let clean = FeedbackText.sanitize(
            "exit 203.0.113.7 v6 2001:db8::7 lan 192.168.1.5 10.0.0.2 172.19.0.1 lo 127.0.0.1 ::1 fe80::1 ver 1.4.2 at 12:34:56 mac aa:bb:cc:dd:ee:ff",
            max: 1000
        )
        XCTAssertFalse(clean.contains("203.0.113.7"))
        XCTAssertFalse(clean.contains("2001:db8::7"))
        for kept in ["192.168.1.5", "10.0.0.2", "172.19.0.1", "127.0.0.1", "::1", "fe80::1", "1.4.2", "12:34:56", "aa:bb:cc:dd:ee:ff"] {
            XCTAssertTrue(clean.contains(kept), kept)
        }
    }

    @MainActor
    func testNoPublicIPReachesAnySectionOfTheRequestBody() async throws {
        var captured: URLRequest?
        let (service, _) = makeService(clock: { self.t0 }) { req in
            captured = req
            return Self.ok(req)
        }
        service.recordError("tunnel to 203.0.113.7 and 2001:db8::7 failed")
        let attachment = service.diagnosticsAttachment(supportReport: "relay 203.0.113.7\nexit 2001:db8::7\nlan 192.168.1.5")
        try await service.sendFeedback(
            rating: 4,
            comment: "my ip is 203.0.113.7 / 2001:db8::7",
            replyTo: "",
            diagnostics: attachment
        )
        let body = String(decoding: try XCTUnwrap(captured?.httpBody), as: UTF8.self)
        XCTAssertFalse(body.contains("203.0.113.7"), "IPv4 leaked into request body")
        XCTAssertFalse(body.contains("2001:db8::7"), "IPv6 leaked into request body")
        XCTAssertTrue(body.contains("192.168.1.5"), "private LAN address is not a leak and stays readable")
    }

    func testReplyToValidation() {
        XCTAssertEqual(FeedbackText.normalizedReplyTo("  user@example.com "), "user@example.com")
        XCTAssertNil(FeedbackText.normalizedReplyTo(""))
        XCTAssertNil(FeedbackText.normalizedReplyTo("not-an-email"))
        XCTAssertNil(FeedbackText.normalizedReplyTo("a b@example.com"))
    }

    func testServerLiteralsAreMaskedBeforeStoring() {
        let masked = FeedbackService.mask(
            "Сервер «Германия · свой» (de.example.com) недоступен, 203.0.113.7",
            literals: ["Германия · свой", "de.example.com", "203.0.113.7", "", "ab"]
        )
        XCTAssertEqual(masked, "Сервер «<server>» (<server>) недоступен, <server>")
    }

    func testServerLiteralsAreMaskedRegardlessOfCase() {
        // Host names are case-insensitive: system errors often print them lowercased.
        let masked = FeedbackService.mask("dial tcp DE.Example.COM:443 refused", literals: ["de.example.com"])
        XCTAssertEqual(masked, "dial tcp <server>:443 refused")
    }

    // MARK: Ledger

    func testLedgerCountsRecoveryEpisodesAndDuration() {
        var ledger = HealthLedger(firstSeen: t0)
        ledger.recordState(protected: true, recovering: false, at: t0, calendar: calendar)
        ledger.recordState(protected: false, recovering: true, at: t0 + 10, calendar: calendar)
        ledger.recordState(protected: false, recovering: true, at: t0 + 20, calendar: calendar) // same episode
        ledger.recordState(protected: true, recovering: false, at: t0 + 70, calendar: calendar)
        let day = ledger.days[HealthLedger.dayKey(t0, calendar: calendar)]
        XCTAssertEqual(day?.recoveringEpisodes, 1)
        XCTAssertEqual(day?.recoveringSeconds, 60)
        XCTAssertEqual(day?.protected, true)
        XCTAssertNil(ledger.recoveringSince)
        XCTAssertEqual(ledger.lastProblemAt, t0 + 10)
    }

    func testLedgerKeepsBoundedRedactedErrorsAndPrunesOldDays() {
        var ledger = HealthLedger(firstSeen: t0)
        for i in 0..<(HealthLedger.keepErrors + 5) {
            ledger.recordError("error \(i) https://panel.example.com/api?token=SECRETVALUE123", at: t0 + Double(i), calendar: calendar)
        }
        XCTAssertEqual(ledger.errorEntries.count, HealthLedger.keepErrors)
        XCTAssertFalse(ledger.errorEntries.contains { $0.message.contains("SECRETVALUE123") })
        ledger.recordState(protected: true, recovering: false, at: t0 + days(40), calendar: calendar)
        XCTAssertNil(ledger.days[HealthLedger.dayKey(t0, calendar: calendar)])
        XCTAssertTrue(ledger.errorEntries.isEmpty)
    }

    func testSummaryHasCountersOnly() {
        var ledger = HealthLedger(firstSeen: t0)
        ledger.recordState(protected: true, recovering: false, at: t0 + days(2), calendar: calendar)
        let summary = ledger.summary(
            appVersion: "1.4.2", macOSVersion: "15.0", architecture: "arm64",
            serverProtocols: ["vless", "VLESS", "amneziawg"], now: t0 + days(2), calendar: calendar
        )
        XCTAssertTrue(summary.contains("servers: 3 (amneziawg=1, vless=2)"))
        XCTAssertTrue(summary.contains("protected days (30d): 1"))
        XCTAssertTrue(summary.contains("days since first launch: 2"))
    }

    // MARK: Prompt policy

    private func calmLedger() -> HealthLedger {
        var ledger = HealthLedger(firstSeen: t0)
        for d in 0..<4 {
            ledger.recordState(protected: true, recovering: false, at: t0 + days(Double(5 + d)), calendar: calendar)
        }
        return ledger
    }

    func testPromptAfterCalmProtectedWeek() {
        let now = t0 + days(8)
        XCTAssertTrue(FeedbackPromptPolicy.shouldPrompt(ledger: calmLedger(), state: .init(), isProtectionActive: true, now: now, calendar: calendar))
        XCTAssertFalse(FeedbackPromptPolicy.shouldPrompt(ledger: calmLedger(), state: .init(), isProtectionActive: false, now: now, calendar: calendar))
    }

    func testNoPromptTooEarlyAfterProblemOrWhenDeclined() {
        XCTAssertFalse(FeedbackPromptPolicy.shouldPrompt(ledger: calmLedger(), state: .init(), isProtectionActive: true, now: t0 + days(6.5), calendar: calendar))

        var withError = calmLedger()
        withError.recordError("boom", at: t0 + days(8) - 3600, calendar: calendar)
        XCTAssertFalse(FeedbackPromptPolicy.shouldPrompt(ledger: withError, state: .init(), isProtectionActive: true, now: t0 + days(8), calendar: calendar))

        let now = t0 + days(8)
        XCTAssertFalse(FeedbackPromptPolicy.shouldPrompt(ledger: calmLedger(), state: .init(neverAskAgain: true), isProtectionActive: true, now: now, calendar: calendar))
        XCTAssertFalse(FeedbackPromptPolicy.shouldPrompt(ledger: calmLedger(), state: .init(lastRatedAt: now - days(100)), isProtectionActive: true, now: now, calendar: calendar))
        XCTAssertFalse(FeedbackPromptPolicy.shouldPrompt(ledger: calmLedger(), state: .init(lastPostponedAt: now - days(10)), isProtectionActive: true, now: now, calendar: calendar))
        XCTAssertTrue(FeedbackPromptPolicy.shouldPrompt(ledger: calmLedger(), state: .init(lastPostponedAt: now - days(31)), isProtectionActive: true, now: now, calendar: calendar))
    }

    // MARK: Crash summaries

    private func ipsData(process: String, bugType: String = "309", simulated: Int = 0, faulting: Bool = true, triggered: Bool = false) -> Data {
        let header: [String: Any] = [
            "app_name": process, "app_version": "1.4.2", "bug_type": bugType, "is_simulated": simulated,
            "timestamp": "2026-12-15 21:11:38.00 +0300", "name": process
        ]
        let body: [String: Any] = [
            "procPath": "/Users/alice/Applications/Nukero.app/Contents/MacOS/NukeroApp",
            "parentProc": "launchd",
            "exception": ["type": "EXC_BREAKPOINT", "signal": "SIGTRAP"],
            "termination": ["indicator": "Trace/BPT trap: 5"],
            "usedImages": [["name": "NukeroApp", "path": "/Users/alice/x"], ["name": "libswiftCore.dylib"]],
            "threads": [
                ["frames": [["imageIndex": 1, "symbol": "idle"]]],
                ["frames": [
                    ["imageIndex": 1, "symbol": "Swift._assertionFailure"],
                    ["imageIndex": 0, "imageOffset": 4096]
                ]]
            ],
            "asi": ["CoreFoundation": ["vless://secret@example.com"]]
        ].merging(faulting ? ["faultingThread": 1] : [:]) { a, _ in a }
        var body2 = body
        if triggered, var threads = body2["threads"] as? [[String: Any]] {
            threads[0]["triggered"] = true
            body2["threads"] = threads
        }
        let h = try! JSONSerialization.data(withJSONObject: header)
        let b = try! JSONSerialization.data(withJSONObject: body2)
        return h + Data("\n".utf8) + b
    }

    func testCrashSummaryTakesOnlyExceptionAndFaultingFrames() throws {
        let summary = try XCTUnwrap(CrashReportSummarizer.summarize(ipsData(process: "NukeroApp")))
        XCTAssertEqual(summary.process, "NukeroApp")
        XCTAssertEqual(summary.version, "1.4.2")
        XCTAssertEqual(summary.exception, "EXC_BREAKPOINT · SIGTRAP · Trace/BPT trap: 5")
        XCTAssertEqual(summary.frames, ["libswiftCore.dylib Swift._assertionFailure", "NukeroApp 0x1000"])
        let encoded = String(data: try JSONEncoder().encode(summary), encoding: .utf8) ?? ""
        XCTAssertFalse(encoded.contains("alice"))
        XCTAssertFalse(encoded.contains("vless"))
        XCTAssertFalse(encoded.contains("launchd"))
    }

    func testCrashSummaryIgnoresForeignSimulatedAndNonCrashReports() {
        XCTAssertNil(CrashReportSummarizer.summarize(ipsData(process: "Telegram")))
        XCTAssertNil(CrashReportSummarizer.summarize(ipsData(process: "NukeroApp", simulated: 1)))
        XCTAssertNil(CrashReportSummarizer.summarize(ipsData(process: "NukeroApp", bugType: "288")))
        XCTAssertNil(CrashReportSummarizer.summarize(Data("garbage".utf8)))
        XCTAssertTrue(CrashReportSummarizer.mayBeOwned(fileName: "nukero-netwatch-2026-12-15-211138.ips"))
        XCTAssertFalse(CrashReportSummarizer.mayBeOwned(fileName: "Telegram_2026-12-15-004721_Mac.diag"))
    }

    // MARK: Service

    @MainActor
    private func makeService(
        dir: URL? = nil,
        clock: @escaping () -> Date,
        configured: Bool = true,
        transport: @escaping (URLRequest) async throws -> (Data, URLResponse)
    ) -> (FeedbackService, UserDefaults) {
        let suite = "FeedbackTests-\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        let url = URL(string: validURL)!
        let service = FeedbackService(
            defaults: defaults,
            crashDirectories: dir.map { [$0] } ?? [],
            now: clock,
            endpoint: { configured ? url : nil },
            transport: transport
        )
        return (service, defaults)
    }

    private static func ok(_ request: URLRequest, body: String = #"{"ok":true,"status":200}"#) -> (Data, URLResponse) {
        (Data(body.utf8), HTTPURLResponse(url: request.url!, statusCode: 200, httpVersion: nil, headerFields: nil)!)
    }

    @MainActor
    func testAutoReportsDefaultOffAndUnconfiguredSendFails() async {
        let (service, _) = makeService(clock: { self.t0 }, configured: false) { req in Self.ok(req) }
        XCTAssertFalse(service.autoReportsEnabled)
        XCTAssertFalse(service.isConfigured)
        do {
            try await service.sendFeedback(rating: 5, comment: "hi", replyTo: "", diagnostics: nil)
            XCTFail("expected notConfigured")
        } catch FeedbackService.SendError.notConfigured {
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    @MainActor
    func testFeedbackRecordIsPostedSanitizedAndMarksRated() async throws {
        var captured: URLRequest?
        let (service, _) = makeService(clock: { self.t0 }) { req in
            captured = req
            return Self.ok(req)
        }
        try await service.sendFeedback(
            rating: 9,
            comment: "great, but vless://11111111-2222-3333-4444-555555555555@example.com fails",
            replyTo: "bad address",
            diagnostics: nil
        )
        let request = try XCTUnwrap(captured)
        XCTAssertEqual(request.httpMethod, "POST")
        XCTAssertEqual(request.url?.host, "script.google.com")
        let record = try JSONDecoder().decode(FeedbackRecord.self, from: try XCTUnwrap(request.httpBody))
        XCTAssertEqual(record.kind, .feedback)
        XCTAssertEqual(record.rating, 5)
        XCTAssertNil(record.replyTo)
        XCTAssertFalse(record.comment?.contains("11111111-2222") ?? true)
        XCTAssertEqual(service.promptState.lastRatedAt, t0)
    }

    @MainActor
    func testRejectedReplySurfacesStatus() async {
        let (service, _) = makeService(clock: { self.t0 }) { req in Self.ok(req, body: #"{"ok":false,"status":429}"#) }
        do {
            try await service.sendFeedback(rating: 3, comment: "", replyTo: "", diagnostics: nil)
            XCTFail("expected rejection")
        } catch FeedbackService.SendError.rejected(let status) {
            XCTAssertEqual(status, 429)
        } catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertNil(service.promptState.lastRatedAt)
    }

    func testCrashWithoutAFaultingThreadSendsNoStack() throws {
        let noThread = try XCTUnwrap(CrashReportSummarizer.summarize(ipsData(process: "NukeroApp", faulting: false)))
        XCTAssertTrue(noThread.frames.isEmpty, "no faulting thread named: the first thread must not be sent as if it crashed")
        XCTAssertFalse(noThread.exception.isEmpty, "exception text is still reported")
        let triggered = try XCTUnwrap(CrashReportSummarizer.summarize(ipsData(process: "NukeroApp", faulting: false, triggered: true)))
        XCTAssertEqual(triggered.frames.count, 1, "a thread marked `triggered` is a valid faulting thread")
        let named = try XCTUnwrap(CrashReportSummarizer.summarize(ipsData(process: "NukeroApp")))
        XCTAssertEqual(named.frames.count, 2)
    }

    @MainActor
    func testRevokingConsentDuringTheFirstSendPreventsTheSecond() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("feedback-consent-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        var clock = Date().addingTimeInterval(-3600)
        var posts = 0
        var holder: FeedbackService?
        let (service, _) = makeService(dir: dir, clock: { clock }) { req in
            posts += 1
            // The owner turns automatic reports off while the first request is in flight.
            await MainActor.run { holder?.autoReportsEnabled = false }
            return Self.ok(req)
        }
        holder = service
        service.scanForNewCrashes()                       // baseline
        clock = Date()
        for name in ["nukero-netwatch-2026-12-15-000001.ips", "nukero-probe-2026-12-15-000002.ips"] {
            let url = dir.appendingPathComponent(name)
            try ipsData(process: name.hasPrefix("nukero-probe") ? "nukero-probe" : "nukero-netwatch").write(to: url)
        }
        service.scanForNewCrashes()
        XCTAssertEqual(service.pendingCrashes.count, 2)
        service.autoReportsEnabled = true
        await service.runMaintenance()
        XCTAssertEqual(posts, 1, "consent is re-checked before every automatic send")
        XCTAssertEqual(service.pendingCrashes.count, 1, "the unsent crash stays pending")

        // An explicit user action (the dashboard button) still sends regardless of the automatic setting.
        await service.sendPendingCrashes()
        XCTAssertEqual(posts, 2)
    }

    @MainActor
    func testCrashScanStartsFromBaselineAndSendsOnce() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("feedback-crash-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        var clock = Date().addingTimeInterval(-3600)
        var posts = 0
        let (service, _) = makeService(dir: dir, clock: { clock }) { req in
            posts += 1
            return Self.ok(req)
        }

        let old = dir.appendingPathComponent("NukeroApp-2026-01-01-000000.ips")
        try ipsData(process: "NukeroApp").write(to: old)
        try FileManager.default.setAttributes([.modificationDate: clock.addingTimeInterval(-60)], ofItemAtPath: old.path)
        service.scanForNewCrashes() // first scan only sets the baseline
        XCTAssertTrue(service.pendingCrashes.isEmpty)

        clock = Date()
        let fresh = dir.appendingPathComponent("nukero-netwatch-2026-12-15-000000.ips")
        try ipsData(process: "nukero-netwatch").write(to: fresh)
        service.scanForNewCrashes()
        XCTAssertEqual(service.pendingCrashes.map(\.summary.process), ["nukero-netwatch"])

        await service.runMaintenance() // auto reports off: nothing sent
        XCTAssertEqual(posts, 0)

        await service.sendPendingCrashes()
        XCTAssertEqual(posts, 1)
        XCTAssertTrue(service.pendingCrashes.isEmpty)
        service.scanForNewCrashes()
        XCTAssertTrue(service.pendingCrashes.isEmpty, "a sent crash is never offered again")
    }
}

extension FeedbackTests {
    @MainActor
    func testLostReplyRetainsEventIdentity() async throws {
        var received = [FeedbackRecord]()
        let (service, _) = makeService(clock: Date.init) { request in
            received.append(try JSONDecoder().decode(FeedbackRecord.self, from: XCTUnwrap(request.httpBody)))
            if received.count == 1 { throw URLError(.timedOut) }
            return Self.ok(request)
        }
        let first = service.makeFeedbackRecord(rating: 1, comment: "", replyTo: "", diagnostics: nil)
        do { try await service.sendFeedback(first); XCTFail() } catch is URLError {}
        try await service.sendFeedback(first)
        try await service.sendFeedback(rating: 5, comment: "", replyTo: "", diagnostics: nil)
        XCTAssertEqual(received.count, 3)
        XCTAssertEqual(received.first, first)
        XCTAssertEqual(received[1], first)
        XCTAssertNotEqual(received[2].eventId, first.eventId)
        XCTAssertEqual(received[2].installId, first.installId)
    }

    // MARK: Usage statistics

    @MainActor
    func testUsageStatisticsNeedConsentAreSentOnceADayAndUseTheirOwnID() async throws {
        var bodies: [[String: Any]] = []
        var clock = t0
        let (service, _) = makeService(clock: { clock }) { req in
            let body = try XCTUnwrap(req.httpBody)
            bodies.append(try XCTUnwrap(try JSONSerialization.jsonObject(with: body) as? [String: Any]))
            return Self.ok(req)
        }
        XCTAssertNil(service.usageConsent)
        await service.sendUsageIfDue()
        service.setUsageConsent(false)
        await service.sendUsageIfDue()
        XCTAssertTrue(bodies.isEmpty, "nothing leaves the Mac without consent")

        service.setUsageConsent(true)
        await service.sendUsageIfDue()
        await service.sendUsageIfDue()
        XCTAssertEqual(bodies.count, 1)
        clock = t0.addingTimeInterval(days(1))
        await service.sendUsageIfDue()
        XCTAssertEqual(bodies.count, 2)

        let first = try XCTUnwrap(bodies.first)
        XCTAssertEqual(first["kind"] as? String, "usage")
        XCTAssertEqual(first["summary"] as? String, "")
        XCTAssertNotEqual(first["installId"] as? String, service.installId)
        XCTAssertEqual(first["installId"] as? String, bodies.last?["installId"] as? String)
        for key in ["comment", "replyTo", "diagnostics", "errors", "crash"] {
            XCTAssertNil(first[key], key)
        }

        service.setUsageConsent(false)
        service.setUsageConsent(true)
        await service.sendUsageIfDue()
        XCTAssertNotEqual(bodies.last?["installId"] as? String, first["installId"] as? String, "revoking forgets the ID")
    }
}
