import XCTest
@testable import NukeroApp

extension NukeroAppTests {
    @MainActor
    func testServerFailoverControllerActivateServerReentrancyGuard() async {
        let gate = AsyncGate()
        let tracker = LockedCounter()

        let mockCli = ClosureCLIExecutor { args, _, _ in
            if args == ["server", "activate", "--stdin"] {
                tracker.increment()
                if tracker.value == 1 { await gate.wait() }
                return CLIResult(exitCode: 0, stdout: "ok", stderr: "")
            }
            if args == ["server", "list", "--json"] {
                return CLIResult(exitCode: 0, stdout: "[]", stderr: "")
            }
            return CLIResult(exitCode: 0, stdout: "", stderr: "")
        }

        var epoch: UInt64 = 0
        let ctrl = ServerFailoverController(
            service: NukeroService(executor: mockCli),
            onToast: { _, _ in },
            onAdvanceEpoch: {
                epoch &+= 1
                return epoch
            },
            onCurrentEpoch: { epoch },
            onRefreshStatus: { _, _ in },
            onReloadRules: {},
            onNeedEnvSnapshot: {
                ServerFailoverController.EnvSnapshot(
                    isProtectionActive: true,
                    isTogglingPower: false,
                    isTogglingPause: false,
                    isUpdatingApp: false,
                    wakeGraceUntil: nil
                )
            }
        )

        let firstTask = Task { await ctrl.activateServer(id: "srv-1") }
        await gate.waitUntilArrived()
        XCTAssertEqual(ctrl.activatingServerId, "srv-1")
        XCTAssertEqual(epoch, 1)

        // Concurrent call (e.g. context menu + auto-failover) must be rejected without clobbering state or epoch
        let secondResult = await ctrl.activateServer(id: "srv-2")
        XCTAssertFalse(secondResult)
        XCTAssertEqual(ctrl.activatingServerId, "srv-1")
        XCTAssertEqual(epoch, 1)
        XCTAssertEqual(tracker.value, 1)

        await gate.open()
        let firstResult = await firstTask.value
        XCTAssertTrue(firstResult)
        XCTAssertNil(ctrl.activatingServerId)
    }
}

extension AmneziaWGAppTests {
    // MARK: Active server switched outside the app

    func testServerListIsStaleWhenBackendReportsAnotherActiveServer() {
        XCTAssertTrue(NukeroViewModel.isServerListStale(statusActiveId: "us", listedActiveId: "awg"))
        XCTAssertTrue(NukeroViewModel.isServerListStale(statusActiveId: "us", listedActiveId: nil))
        XCTAssertFalse(NukeroViewModel.isServerListStale(statusActiveId: "us", listedActiveId: "us"))
        XCTAssertFalse(NukeroViewModel.isServerListStale(statusActiveId: nil, listedActiveId: "awg"))
        XCTAssertFalse(NukeroViewModel.isServerListStale(statusActiveId: "", listedActiveId: "awg"))
    }

    // MARK: Exit IP in the menu bar

    private func menuStatus(on: Bool, server: String?, ip: String?) throws -> SystemStatus {
        var object: [String: Any] = [
            "isProtectionOn": on, "pfEnabled": on, "pfRulesCount": on ? 10 : 0, "pfBlockedPackets": 0,
            "xrayRunning": ["running": on], "singboxRunning": ["running": on],
        ]
        if let server { object["activeServerId"] = server }
        if let ip { object["exitIp"] = ip }
        return try JSONDecoder().decode(SystemStatus.self, from: JSONSerialization.data(withJSONObject: object))
    }

    func testExitIPIsKeptOnlyForTheSameRunningServer() throws {
        let known = try menuStatus(on: true, server: "awg", ip: "203.0.113.5")
        XCTAssertTrue(NukeroViewModel.shouldKeepExitIP(previous: known, new: try menuStatus(on: true, server: "awg", ip: nil)),
                      "a fast status or a timed-out lookup does not blank a known exit")
        XCTAssertFalse(NukeroViewModel.shouldKeepExitIP(previous: known, new: try menuStatus(on: true, server: "xray", ip: nil)),
                       "after a failover the old exit IP belongs to the previous server")
        XCTAssertFalse(NukeroViewModel.shouldKeepExitIP(previous: known, new: try menuStatus(on: false, server: "awg", ip: nil)))
        XCTAssertFalse(NukeroViewModel.shouldKeepExitIP(previous: known, new: try menuStatus(on: true, server: "awg", ip: "203.0.113.9")))
        XCTAssertFalse(NukeroViewModel.shouldKeepExitIP(previous: try menuStatus(on: true, server: "awg", ip: nil),
                                                          new: try menuStatus(on: true, server: "awg", ip: nil)))
    }

    func testExitIPRetriesBackOff() {
        XCTAssertEqual(NukeroViewModel.exitIPRetryDelays.first, 0, "the first lookup runs at once")
        XCTAssertEqual(NukeroViewModel.exitIPRetryDelays, NukeroViewModel.exitIPRetryDelays.sorted())
        XCTAssertLessThanOrEqual(NukeroViewModel.exitIPRetryDelays.count, 5, "bounded: no endless lookups")
    }

    func testExitLocationSplitsOffTheProvider() {
        let split = NukeroViewModel.splitExitLocation("Frankfurt am Main, DE (AS56971 Cgi Global Limited)")
        XCTAssertEqual(split?.place, "Frankfurt am Main, DE")
        XCTAssertEqual(split?.org, "AS56971 Cgi Global Limited")
        XCTAssertEqual(NukeroViewModel.splitExitLocation("DE ()")?.place, "DE")
        XCTAssertNil(NukeroViewModel.splitExitLocation("DE ()")?.org)
        XCTAssertEqual(NukeroViewModel.splitExitLocation("Amsterdam, NL")?.place, "Amsterdam, NL")
        XCTAssertNil(NukeroViewModel.splitExitLocation("  "))
        XCTAssertNil(NukeroViewModel.splitExitLocation(nil))
    }

    // MARK: Failover (owned by nukero-netwatch; the app shows it and changes the setting)

    func testStatusDecodesTheFailoverBlock() throws {
        let json = """
        {
          "isProtectionOn": true, "pfEnabled": true, "pfRulesCount": 14, "pfBlockedPackets": 0,
          "xrayRunning": {"running": true, "pid": 1, "gid": 889, "user": "_nukero_proxy"},
          "singboxRunning": {"running": true, "pid": 2, "gid": 890, "user": "root"},
          "failover": {
            "enabled": true,
            "state": {
              "phase": "cooldown", "updatedAt": 1700000000, "lastProbeOk": false, "latencyMs": null,
              "consecutiveFailures": 5, "cooldownUntil": 4102444800, "nextFailbackAt": null,
              "activeServerId": "xray-de", "preferredServerId": "awg-de", "message": null,
              "lastSwitch": {"reason": "failover", "at": 1699999990, "fromServerId": "awg-de", "toServerId": "xray-de"}
            }
          }
        }
        """
        let status = try JSONDecoder().decode(SystemStatus.self, from: Data(json.utf8))
        let failover = try XCTUnwrap(status.failover)
        XCTAssertTrue(failover.enabled)
        XCTAssertEqual(failover.phase, .cooldown)
        XCTAssertNotNil(failover.cooldownEnd(now: Date(timeIntervalSince1970: 1_700_000_000)))
        XCTAssertTrue(failover.isOnFallback)
        XCTAssertFalse(failover.isActing)
        XCTAssertEqual(failover.state?.lastSwitch?.toServerId, "xray-de")
    }

    func testStatusWithoutFailoverBlockMeansAnOldBackend() throws {
        let json = """
        {"isProtectionOn": false, "pfEnabled": false, "pfRulesCount": 0, "pfBlockedPackets": 0,
         "xrayRunning": {"running": false}, "singboxRunning": {"running": false}}
        """
        XCTAssertNil(try JSONDecoder().decode(SystemStatus.self, from: Data(json.utf8)).failover)
        let garbled = json.replacingOccurrences(of: "\"isProtectionOn\": false,", with: "\"isProtectionOn\": false, \"failover\": 7,")
        XCTAssertNil(try JSONDecoder().decode(SystemStatus.self, from: Data(garbled.utf8)).failover,
                     "a malformed block never breaks the whole status")
    }

    func testFailoverStatusDecodesBackupOrder() throws {
        let legacy = try JSONDecoder().decode(FailoverStatus.self, from: Data("{\"enabled\": true, \"state\": null}".utf8))
        XCTAssertNil(legacy.order, "a backend before the setting means automatic order")
        XCTAssertEqual(legacy.excluded, [])

        let auto = try JSONDecoder().decode(FailoverStatus.self, from: Data(
            "{\"enabled\": true, \"failback\": true, \"state\": null, \"order\": null, \"excluded\": [\"c\"]}".utf8))
        XCTAssertNil(auto.order)
        XCTAssertEqual(auto.excluded, ["c"])

        let ordered = try JSONDecoder().decode(FailoverStatus.self, from: Data(
            "{\"enabled\": false, \"state\": null, \"order\": [\"b\", \"a\"], \"excluded\": []}".utf8))
        XCTAssertEqual(ordered.order, ["b", "a"])
        XCTAssertEqual(ordered, FailoverStatus(enabled: false, state: nil, order: ["b", "a"]))
        let roundTrip = try JSONDecoder().decode(FailoverStatus.self, from: JSONEncoder().encode(ordered))
        XCTAssertEqual(roundTrip, ordered)
    }

    func testFailoverCooldownEndsOnlyInCooldownAndInTheFuture() {
        let now = Date(timeIntervalSince1970: 1_000)
        let cooling = FailoverStatus(enabled: true, state: .init(phase: "cooldown", cooldownUntil: 1_060))
        XCTAssertEqual(cooling.cooldownEnd(now: now), Date(timeIntervalSince1970: 1_060))
        XCTAssertNil(cooling.cooldownEnd(now: Date(timeIntervalSince1970: 1_061)))
        let healthy = FailoverStatus(enabled: true, state: .init(phase: "healthy", cooldownUntil: 1_060))
        XCTAssertNil(healthy.cooldownEnd(now: now))
    }

    func testSwitchAnnouncementOnlyForNews() {
        let now = Date(timeIntervalSince1970: 10_000)
        let fresh = FailoverStatus.Switch(reason: "failover", at: 9_900, fromServerId: "a", toServerId: "b")
        let old = FailoverStatus.Switch(reason: "failover", at: 1_000, fromServerId: "a", toServerId: "b")
        XCTAssertTrue(ServerFailoverController.shouldAnnounce(fresh, lastAnnouncedAt: nil, now: now))
        XCTAssertFalse(ServerFailoverController.shouldAnnounce(old, lastAnnouncedAt: nil, now: now),
                       "a switch from long ago is history on first launch")
        XCTAssertFalse(ServerFailoverController.shouldAnnounce(fresh, lastAnnouncedAt: 9_900, now: now))
        XCTAssertTrue(ServerFailoverController.shouldAnnounce(fresh, lastAnnouncedAt: 9_000, now: now))
        XCTAssertFalse(ServerFailoverController.shouldAnnounce(nil, lastAnnouncedAt: nil, now: now))
    }

    func testSwitchMessageNamesBothServers() {
        let awg = ServerProfile(id: "awg-de", name: "Германия AWG", protocol: "amneziawg", host: "203.0.113.5", port: 443,
                                transport: "udp", security: "awg", isActive: false, engine: "awg")
        let xray = ServerProfile(id: "xray-de", name: "Германия Xray", protocol: "vless", host: "203.0.113.6", port: 443,
                                 transport: "tcp", security: "reality", isActive: true, engine: nil)
        let failover = FailoverStatus.Switch(reason: "failover", at: 1, fromServerId: "awg-de", toServerId: "xray-de")
        XCTAssertEqual(ServerFailoverController.switchMessage(failover, servers: [awg, xray]),
                       "Сервер «Германия AWG» не отвечал — защита переключена на «Германия Xray»")
        let back = FailoverStatus.Switch(reason: "failback", at: 2, fromServerId: "xray-de", toServerId: "awg-de")
        XCTAssertEqual(ServerFailoverController.switchNotification(failover).title, "VPN перешёл на резервный сервер")
        XCTAssertEqual(ServerFailoverController.switchNotification(back).title, "VPN снова на основном сервере")
        XCTAssertTrue(ServerFailoverController.switchMessage(back, servers: [awg, xray]).contains("«Германия AWG»"))
        XCTAssertTrue(ServerFailoverController.switchMessage(back, servers: []).contains("другой сервер"))
    }

    @MainActor
    func testToggleStoresTheSettingInTheBackend() async {
        let calls = LockedValue<[[String]]>([])
        let mockCli = ClosureCLIExecutor { args, _, _ in
            calls.value = calls.value + [args]
            return CLIResult(exitCode: 0, stdout: "{\"status\": \"ok\"}", stderr: "")
        }
        var refreshed = 0
        let ctrl = ServerFailoverController(
            service: NukeroService(executor: mockCli),
            onToast: { _, _ in },
            onAdvanceEpoch: { 0 },
            onCurrentEpoch: { 0 },
            onRefreshStatus: { _, _ in refreshed += 1 },
            onReloadRules: {},
            onNeedEnvSnapshot: {
                ServerFailoverController.EnvSnapshot(isProtectionActive: true, isTogglingPower: false,
                                                     isTogglingPause: false, isUpdatingApp: false, wakeGraceUntil: nil)
            }
        )
        XCTAssertFalse(ctrl.isFailoverAvailable)
        let key = ServerFailoverController.legacyAutoFailoverKey
        let saved = UserDefaults.standard.object(forKey: key)
        defer { UserDefaults.standard.set(saved, forKey: key) }
        UserDefaults.standard.removeObject(forKey: key)
        ctrl.applyBackendFailover(FailoverStatus(enabled: true, state: nil))
        XCTAssertTrue(ctrl.isFailoverAvailable)
        XCTAssertTrue(ctrl.autoFailoverEnabled)
        await ctrl.setAutoFailover(false)
        XCTAssertEqual(calls.value, [["failover", "off"]])
        XCTAssertEqual(refreshed, 1)
    }
}
