import XCTest
@testable import NukeroApp

final class NukeroAppTests: XCTestCase {

    /// UI text is pinned to Russian (the source language) so the machine's language never matters.
    override class func setUp() {
        super.setUp()
        L10n.overrideForTesting("ru")
    }

    func testSystemStatusDecodesWithAndWithoutPauseUntil() throws {
        let baseJson = """
        {
          "isProtectionOn": false,
          "pfEnabled": false,
          "pfRulesCount": 0,
          "pfBlockedPackets": 0,
          "xrayRunning": { "running": true, "pid": 123, "gid": "889", "user": "_nukero_proxy" },
          "singboxRunning": { "running": false, "pid": null, "gid": null, "user": null },
          "utunInterface": null,
          "exitIp": null,
          "exitLocation": null,
          "relayIp": null,
          "activeServerId": null,
          "activeServerName": null,
          "clashApiUrl": "127.0.0.1:9090",
          "clashApiSecret": "abc"
        }
        """
        let statusWithout = try JSONDecoder().decode(SystemStatus.self, from: Data(baseJson.utf8))
        XCTAssertNil(statusWithout.pauseUntil)

        let withPauseJson = baseJson.replacingOccurrences(of: "\"clashApiSecret\": \"abc\"", with: "\"clashApiSecret\": \"abc\",\n  \"pauseUntil\": 1800000300")
        let statusWith = try JSONDecoder().decode(SystemStatus.self, from: Data(withPauseJson.utf8))
        XCTAssertEqual(statusWith.pauseUntil, 1800000300)

        // Advisory warnings: absent fields decode to none; present ones merge network-first, deduplicated.
        XCTAssertEqual(statusWithout.advisoryWarnings, [])
        let warnedJson = baseJson.replacingOccurrences(
            of: "\"clashApiSecret\": \"abc\"",
            with: "\"clashApiSecret\": \"abc\",\n  \"networkWarnings\": [\"ipv6-only\"],\n  \"dnsWarnings\": [\"dns-a\", \"ipv6-only\", \"\"]"
        )
        let warned = try JSONDecoder().decode(SystemStatus.self, from: Data(warnedJson.utf8))
        XCTAssertEqual(warned.advisoryWarnings, ["ipv6-only", "dns-a"])
    }

    func testServerPingAndUpdateCheckDecoding() throws {
        let pingJson = """
        [
          {"id": "s1", "name": "Fast", "host": "203.0.113.10", "ip": "203.0.113.10", "port": 443, "latencyMs": 32, "reachable": true, "error": null},
          {"id": "s2", "name": "Down", "host": "203.0.113.20", "ip": "203.0.113.20", "port": 443, "latencyMs": null, "reachable": false, "error": "timed out"}
        ]
        """
        let pings = try JSONDecoder().decode([ServerPingResult].self, from: Data(pingJson.utf8))
        XCTAssertEqual(pings.count, 2)
        XCTAssertTrue(pings[0].reachable)
        XCTAssertEqual(pings[0].latencyMs, 32)
        XCTAssertFalse(pings[1].reachable)

        let updJson = """
        {
          "updateAvailable": false,
          "backendUpdateNeeded": false,
          "frontendUpdateNeeded": false,
          "remoteAheadCount": 0,
          "localDirty": false,
          "headCommit": "8fc61f4",
          "installedBackendHash": "abcdef123456",
          "currentBackendHash": "abcdef123456",
          "installedFrontendHash": "123456abcdef",
          "currentFrontendHash": "123456abcdef"
        }
        """
        let upd = try JSONDecoder().decode(UpdateCheckResult.self, from: Data(updJson.utf8))
        XCTAssertFalse(upd.updateAvailable)
        XCTAssertEqual(upd.headCommit, "8fc61f4")
    }

    func testProtectionStateInvariantsAndUpdateFetchFailedDecoding() throws {
        XCTAssertFalse(ProtectionState.off.isProtectionActive)
        XCTAssertFalse(ProtectionState.off.isTogglingPower)

        XCTAssertFalse(ProtectionState.turningOn.isProtectionActive)
        XCTAssertTrue(ProtectionState.turningOn.isTogglingPower)

        let loadingState = ProtectionState.on(exitIP: .loading)
        XCTAssertTrue(loadingState.isProtectionActive)
        XCTAssertFalse(loadingState.isTogglingPower)
        XCTAssertTrue(loadingState.isResolvingExitIP)

        let resolvedState = ProtectionState.on(exitIP: .resolved("203.0.113.1"))
        XCTAssertTrue(resolvedState.isProtectionActive)
        XCTAssertFalse(resolvedState.isResolvingExitIP)

        let updJson = """
        {
          "updateAvailable": false,
          "backendUpdateNeeded": false,
          "frontendUpdateNeeded": false,
          "remoteAheadCount": 0,
          "localDirty": false,
          "headCommit": "ba4d92c",
          "installedBackendHash": "abcdef123456",
          "currentBackendHash": "abcdef123456",
          "installedFrontendHash": "123456abcdef",
          "currentFrontendHash": "123456abcdef",
          "fetchFailed": true
        }
        """
        let upd = try JSONDecoder().decode(UpdateCheckResult.self, from: Data(updJson.utf8))
        XCTAssertEqual(upd.fetchFailed, true)
    }

    func testProtectionStateTunnelRecoveringAndDomainValidation() {
        let recovering = ProtectionState.tunnelRecovering
        XCTAssertFalse(recovering.isProtectionActive)
        XCTAssertTrue(recovering.isKillSwitchArmed)
        XCTAssertTrue(recovering.isTunnelRecovering)
        XCTAssertFalse(recovering.isTogglingPower)

        XCTAssertTrue(NukeroViewModel.isValidDomainHost("example.com"))
        XCTAssertTrue(NukeroViewModel.isValidDomainHost("sub.domain.ru"))
        XCTAssertTrue(NukeroViewModel.isValidDomainHost("xn--e1afmkfd.xn--p1ai"))

        XCTAssertFalse(NukeroViewModel.isValidDomainHost("*.example.com"))
        XCTAssertFalse(NukeroViewModel.isValidDomainHost("foo bar.com"))
        XCTAssertFalse(NukeroViewModel.isValidDomainHost("example.com/path"))
        XCTAssertFalse(NukeroViewModel.isValidDomainHost("bad..example.com"))
        XCTAssertFalse(NukeroViewModel.isValidDomainHost(".example.com"))
        XCTAssertFalse(NukeroViewModel.isValidDomainHost("-bad.example.com"))
        XCTAssertFalse(NukeroViewModel.isValidDomainHost("203.0.113.10"))
    }

    func testSystemStatusDecodesNetwatchActivePresentAndAbsent() throws {
        // Must use standard JSONDecoder() (.useDefaultKeys) identical to NukeroService
        let decoder = JSONDecoder()

        let basePayload = """
        {
          "isProtectionOn": true,
          "pfActive": true,
          "utunActive": true,
          "coresAlive": true,
          "pfEnabled": true,
          "pfRulesCount": 12,
          "pfBlockedPackets": 0,
          "xrayRunning": {"running": true, "pid": 100, "gid": "889", "user": "_nukero_proxy"},
          "singboxRunning": {"running": true, "pid": 101, "gid": 890, "user": "root"},
          "utunInterface": "utun99"
        """

        let withTrue = (basePayload + ", \"netwatchActive\": true, \"captivePauseActive\": false }").data(using: .utf8)!
        let decodedTrue = try decoder.decode(SystemStatus.self, from: withTrue)
        XCTAssertEqual(decodedTrue.netwatchActive, true)
        XCTAssertEqual(decodedTrue.captivePauseActive, false)
        XCTAssertEqual(decodedTrue.pfActive, true)
        XCTAssertEqual(decodedTrue.utunActive, true)
        XCTAssertEqual(decodedTrue.coresAlive, true)

        let withFalse = (basePayload + ", \"netwatchActive\": false, \"captivePauseActive\": true }").data(using: .utf8)!
        let decodedFalse = try decoder.decode(SystemStatus.self, from: withFalse)
        XCTAssertEqual(decodedFalse.netwatchActive, false)
        XCTAssertEqual(decodedFalse.captivePauseActive, true)

        let withoutField = (basePayload + " }").data(using: .utf8)!
        let decodedAbsent = try decoder.decode(SystemStatus.self, from: withoutField)
        XCTAssertNil(decodedAbsent.netwatchActive)
        XCTAssertNil(decodedAbsent.captivePauseActive)

        // Transitional CLI/App skew fallback: legacy snake_case keys decode cleanly too
        let legacySkew = """
        {
          "isProtectionOn": false,
          "pf_active": true,
          "utun_active": false,
          "cores_alive": false,
          "netwatch_active": true,
          "captive_pause_active": true,
          "pfEnabled": true,
          "pfRulesCount": 5,
          "pfBlockedPackets": 0,
          "xrayRunning": {"running": false, "pid": null, "gid": null, "user": null},
          "singboxRunning": {"running": false, "pid": null, "gid": null, "user": null},
          "utunInterface": null
        }
        """.data(using: .utf8)!
        let decodedSkew = try decoder.decode(SystemStatus.self, from: legacySkew)
        XCTAssertEqual(decodedSkew.netwatchActive, true)
        XCTAssertEqual(decodedSkew.captivePauseActive, true)
        XCTAssertEqual(decodedSkew.pfActive, true)
        XCTAssertEqual(decodedSkew.utunActive, false)
        XCTAssertEqual(decodedSkew.coresAlive, false)
    }

    func testTunnelTransitionNoticeOnlyForArmedDropAndRecovery() {
        XCTAssertEqual(TunnelTransitionNotice.event(from: .on(exitIP: .idle), to: .tunnelRecovering), .dropped)
        XCTAssertEqual(TunnelTransitionNotice.event(from: .tunnelRecovering, to: .on(exitIP: .loading)), .recovered)
        // Deliberate user transitions and exit-IP refreshes must stay silent.
        XCTAssertNil(TunnelTransitionNotice.event(from: .on(exitIP: .idle), to: .turningOff))
        XCTAssertNil(TunnelTransitionNotice.event(from: .turningOn, to: .on(exitIP: .idle)))
        XCTAssertNil(TunnelTransitionNotice.event(from: .on(exitIP: .loading), to: .on(exitIP: .resolved("203.0.113.7"))))
        XCTAssertNil(TunnelTransitionNotice.event(from: .tunnelRecovering, to: .off))
    }

    func testStatusJsonContractDecodesInSwiftSystemStatus() async throws {
        let activeJSON = """
        {
          "isProtectionOn": true, "pfActive": true, "utunActive": true, "coresAlive": true,
          "netwatchActive": true, "captivePauseActive": false, "pfEnabled": true,
          "pfRulesCount": 14, "pfBlockedPackets": 7,
          "xrayRunning": {"running": true, "pid": 201, "gid": "889", "user": "_nukero_proxy"},
          "upstream": {"engine": "xray", "running": true, "pid": 201, "user": "_nukero_proxy", "gid": "889", "lastHandshakeAgeSec": null},
          "singboxRunning": {"running": true, "pid": 202, "gid": 890, "user": "root"},
          "utunInterface": "utun99", "conflictingTunnels": [], "foreignSystemProxies": [],
          "conflictingDns": [], "dnsWarnings": [], "networkWarnings": [],
          "exitIp": null, "exitLocation": null, "relayIp": "203.0.113.10",
          "activeServerId": null, "activeServerName": null,
          "clashApiUrl": "127.0.0.1:9090", "clashApiSecret": null, "pauseUntil": null
        }
        """
        let activeStatus = try JSONDecoder().decode(SystemStatus.self, from: Data(activeJSON.utf8))
        XCTAssertTrue(activeStatus.isProtectionOn)
        XCTAssertEqual(activeStatus.pfActive, true)
        XCTAssertEqual(activeStatus.utunActive, true)
        XCTAssertEqual(activeStatus.coresAlive, true)
        XCTAssertEqual(activeStatus.netwatchActive, true)
        XCTAssertEqual(activeStatus.captivePauseActive, false)
        XCTAssertEqual(activeStatus.upstreamEngine, .xray)
        XCTAssertEqual(activeStatus.upstream?.running, true)
        XCTAssertNil(activeStatus.upstream?.handshakeDescription)

        // AmneziaWG engine: protection follows the AWG daemon although Xray is stopped.
        let awgJSON = """
        {
          "isProtectionOn": true, "pfActive": true, "utunActive": true, "coresAlive": true,
          "netwatchActive": true, "captivePauseActive": false, "pfEnabled": true,
          "pfRulesCount": 14, "pfBlockedPackets": 7,
          "xrayRunning": {"running": false, "pid": null, "gid": null, "user": null},
          "upstream": {"engine": "awg", "running": true, "pid": 301, "user": "_nukero_proxy", "gid": "nukero-proxy", "lastHandshakeAgeSec": 12},
          "singboxRunning": {"running": true, "pid": 202, "gid": 890, "user": "root"},
          "utunInterface": "utun99", "conflictingTunnels": [], "foreignSystemProxies": [],
          "conflictingDns": [], "dnsWarnings": [], "networkWarnings": [],
          "exitIp": null, "exitLocation": null, "relayIp": "203.0.113.10",
          "activeServerId": null, "activeServerName": null,
          "clashApiUrl": "127.0.0.1:9090", "clashApiSecret": null, "pauseUntil": null
        }
        """
        let awgStatus = try JSONDecoder().decode(SystemStatus.self, from: Data(awgJSON.utf8))
        XCTAssertTrue(awgStatus.isProtectionOn)
        XCTAssertEqual(awgStatus.coresAlive, true)
        XCTAssertFalse(awgStatus.xrayRunning.running)
        XCTAssertEqual(awgStatus.upstreamEngine, .amneziaWG)
        XCTAssertEqual(awgStatus.upstreamProcess.pid, 301)
        XCTAssertEqual(awgStatus.upstreamProcess.running, true)
        let age = try XCTUnwrap(awgStatus.upstream?.lastHandshakeAgeSec)
        XCTAssertTrue((12...20).contains(age), "handshake age \(age)")
        XCTAssertFalse(awgStatus.upstream?.isHandshakeStale ?? true)

        let pausedJSON = """
        {
          "isProtectionOn": false, "pfActive": true, "utunActive": false, "coresAlive": false,
          "netwatchActive": false, "captivePauseActive": true, "pfEnabled": true,
          "pfRulesCount": 5, "pfBlockedPackets": 0,
          "xrayRunning": {"running": false, "pid": null, "gid": null, "user": null},
          "upstream": {"engine": "xray", "running": false, "pid": null, "user": null, "gid": null, "lastHandshakeAgeSec": null},
          "singboxRunning": {"running": false, "pid": null, "gid": null, "user": null},
          "utunInterface": null, "conflictingTunnels": [], "foreignSystemProxies": [],
          "conflictingDns": [], "dnsWarnings": [], "networkWarnings": [],
          "exitIp": null, "exitLocation": null, "relayIp": "203.0.113.10",
          "activeServerId": null, "activeServerName": null,
          "clashApiUrl": "127.0.0.1:9090", "clashApiSecret": null, "pauseUntil": null
        }
        """
        let pausedStatus = try JSONDecoder().decode(SystemStatus.self, from: Data(pausedJSON.utf8))
        XCTAssertFalse(pausedStatus.isProtectionOn)
        XCTAssertNil(pausedStatus.pauseUntil)
        XCTAssertEqual(pausedStatus.netwatchActive, false)
        XCTAssertEqual(pausedStatus.captivePauseActive, true)

        // Verify NukeroViewModel maps expired pauseUntil + surviving pause_token to .off (NOT .tunnelRecovering)
        let mockCli = ClosureCLIExecutor { args, _, _ in
            if args.first == "status" {
                return CLIResult(exitCode: 1, stdout: pausedJSON, stderr: "")
            }
            return CLIResult(exitCode: 0, stdout: "", stderr: "")
        }
        let vm = await MainActor.run {
            NukeroViewModel(service: NukeroService(executor: mockCli), startBackgroundTasks: false)
        }
        await vm.refreshStatus(fast: true)
        await MainActor.run {
            XCTAssertEqual(vm.protectionState, .off)
            XCTAssertFalse(vm.isTunnelRecovering)
            XCTAssertEqual(vm.status.captivePauseActive, true)
        }
    }
}
