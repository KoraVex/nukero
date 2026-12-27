import XCTest
import Observation
@testable import NukeroApp

extension NukeroAppTests {
    func testCanonicalProcessTargetAndDomainHelpers() {
        let nested = NukeroViewModel.canonicalProcessTarget(
            from: "/Applications/Cursor.app/Contents/Frameworks/Cursor Helper.app/Contents/MacOS/Cursor Helper"
        )
        XCTAssertEqual(nested.name, "Cursor")
        XCTAssertEqual(nested.path, "/Applications/Cursor.app")

        let cli = NukeroViewModel.canonicalProcessTarget(from: "/opt/homebrew/bin/node")
        XCTAssertEqual(cli.name, "node")
        XCTAssertEqual(cli.path, "/opt/homebrew/bin/node")

        XCTAssertTrue(NukeroViewModel.isValidDomainHost("api.anthropic.com"))
        XCTAssertFalse(NukeroViewModel.isValidDomainHost("1.1.1.1"))
        XCTAssertFalse(NukeroViewModel.isValidDomainHost("—"))
        XCTAssertEqual(NukeroViewModel.rootDomain(from: "api.anthropic.com"), "anthropic.com")
        XCTAssertNil(NukeroViewModel.rootDomain(from: "anthropic.com"))
    }

    @MainActor
    func testDomainControllersStateAndObjectWillChangeForwarding() {
        var toasts: [(String, Bool)] = []
        let store = RulesStore(
            onToast: { msg, isErr in toasts.append((msg, isErr)) },
            onRefreshStatus: {}
        )
        store.addDomain(input: "https://WWW.Claude.AI/chat", action: .proxy)
        XCTAssertEqual(store.rules.domains.count, 1)
        XCTAssertEqual(store.rules.domains[0].domain, "claude.ai")
        XCTAssertTrue(store.hasUnappliedChanges)

        // Duplicate domain is rejected with error toast
        store.addDomain(input: "claude.ai", action: .direct)
        XCTAssertEqual(store.rules.domains.count, 1)
        XCTAssertEqual(toasts.last?.1, true)

        // Discard restores lastAppliedRules
        store.discardChanges()
        XCTAssertTrue(store.rules.domains.isEmpty)
        XCTAssertFalse(store.hasUnappliedChanges)

        // DiagnosticsController markdown generation
        let diag = DiagnosticsController(
            onToast: { _, _ in },
            onNeedStateSnapshot: {
                DiagnosticsController.StateSnapshot(
                    isProtectionActive: true,
                    status: .initial,
                    activeServerName: "TestNode"
                )
            }
        )
        let md = diag.buildSupportReport()
        XCTAssertTrue(md.contains("# Nukero Support Report"))
        XCTAssertTrue(md.contains("- **Protection Active:** true"))
        XCTAssertFalse(md.contains("TestNode"), "the support report never names the active server")

        // PauseSessionController countdown formatting
        let pauseCtrl = PauseSessionController(
            onToast: { _, _ in },
            onAdvanceEpoch: { 1 },
            onCurrentEpoch: { 1 },
            onIsTogglingPower: { false },
            onIsProtectionActive: { false },
            onRefreshStatus: { _, _ in },
            onWakeSettled: {}
        )
        pauseCtrl.setPauseEndDate(Date().addingTimeInterval(120))
        XCTAssertTrue(pauseCtrl.isPauseActive)
        XCTAssertNotNil(pauseCtrl.menuBarPauseText)
        pauseCtrl.setPauseEndDate(nil)
        XCTAssertFalse(pauseCtrl.isPauseActive)

        // Observation tracks forwarded child state granularly: a rules edit must invalidate
        // readers of `vm.rules` but not readers of unrelated state such as `vm.servers`.
        let vm = NukeroViewModel(service: .shared, startBackgroundTasks: false)
        let rulesReaderInvalidated = LockedValue<Bool>(false)
        let serversReaderInvalidated = LockedValue<Bool>(false)
        withObservationTracking { _ = vm.rules } onChange: { rulesReaderInvalidated.value = true }
        withObservationTracking { _ = vm.servers } onChange: { serversReaderInvalidated.value = true }
        vm.rulesStore.addDomain(input: "openai.com", action: .proxy)
        XCTAssertTrue(rulesReaderInvalidated.value)
        XCTAssertFalse(serversReaderInvalidated.value)
    }

    func testPresetsDecodeLegacyRulesWithoutUdpProxy() throws {
        let legacy = #"{"aiServicesProxy": true, "ruDirect": false, "blockQuic": true}"#
        let presets = try JSONDecoder().decode(PresetsConfig.self, from: Data(legacy.utf8))
        XCTAssertFalse(presets.ruDirect)
        XCTAssertTrue(presets.udpProxy, "rules.json from older versions must default to UDP via tunnel")

        var off = presets
        off.udpProxy = false
        let roundTrip = try JSONDecoder().decode(PresetsConfig.self, from: JSONEncoder().encode(off))
        XCTAssertEqual(roundTrip, off)
    }

    func testLanAllowValidatorAndStatusDecoding() throws {
        XCTAssertTrue(LanAllowValidator.isValidRFC1918HostIP("10.0.0.1"))
        XCTAssertTrue(LanAllowValidator.isValidRFC1918HostIP("172.16.0.5"))
        XCTAssertTrue(LanAllowValidator.isValidRFC1918HostIP("172.31.255.254"))
        XCTAssertTrue(LanAllowValidator.isValidRFC1918HostIP("192.168.1.1"))

        XCTAssertFalse(LanAllowValidator.isValidRFC1918HostIP("8.8.8.8"))
        XCTAssertFalse(LanAllowValidator.isValidRFC1918HostIP("127.0.0.1"))
        XCTAssertFalse(LanAllowValidator.isValidRFC1918HostIP("169.254.1.1"))
        XCTAssertFalse(LanAllowValidator.isValidRFC1918HostIP("172.32.0.1"))
        XCTAssertFalse(LanAllowValidator.isValidRFC1918HostIP("192.168.1.0/24"))
        XCTAssertFalse(LanAllowValidator.isValidRFC1918HostIP("google.com"))

        let json = """
        {
          "enabled": true,
          "hosts": [
            {"ip": "192.168.1.1", "label": "Роутер"},
            {"ip": "192.168.1.50", "label": "ТВ"}
          ],
          "activePfIps": ["192.168.1.1", "192.168.1.50"],
          "default_gateway": "192.168.1.1"
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(LanAllowStatus.self, from: json)
        XCTAssertTrue(decoded.enabled)
        XCTAssertEqual(decoded.hosts.count, 2)
        XCTAssertEqual(decoded.defaultGateway, "192.168.1.1")
        XCTAssertEqual(decoded.activePfIps, ["192.168.1.1", "192.168.1.50"])
    }

    func testLanDiscoverResponseDecodesDevices() throws {
        let json = """
        {
          "interface": "en0",
          "subnet": "192.168.1.0/24",
          "devices": [
            {
              "ip": "192.168.1.1",
              "mac": "50:ff:20:ab:b8:90",
              "hostname": null,
              "vendor": "Keenetic",
              "services": ["Web", "SSH"],
              "suggested_label": "Роутер (Keenetic)",
              "is_gateway": true
            },
            {
              "ip": "192.168.1.50",
              "mac": "24:0a:c4:11:22:33",
              "hostname": "esp32-lamp",
              "vendor": "Espressif",
              "services": ["ADB"],
              "suggested_label": "esp32-lamp (ADB)",
              "is_gateway": false
            }
          ]
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(LanDiscoverResponse.self, from: json)
        XCTAssertEqual(decoded.interface, "en0")
        XCTAssertEqual(decoded.subnet, "192.168.1.0/24")
        XCTAssertEqual(decoded.devices.count, 2)
        XCTAssertTrue(decoded.devices[0].isGateway)
        XCTAssertEqual(decoded.devices[0].suggestedLabel, "Роутер (Keenetic)")
        XCTAssertEqual(decoded.devices[1].hostname, "esp32-lamp")
        XCTAssertEqual(decoded.devices[1].services, ["ADB"])
    }

    @MainActor
    func testRulesStoreApplyChangesUsesSnapshotWhenEditedMidFlight() async {
        let gate = AsyncGate()
        let appliedPayloads = LockedValue<[UserRules]>([])

        let mockCli = ClosureCLIExecutor { args, stdinData, _ in
            if args == ["rules", "apply", "--stdin"] {
                if let stdinData, let decoded = try? JSONDecoder().decode(UserRules.self, from: stdinData) {
                    appliedPayloads.value = appliedPayloads.value + [decoded]
                }
                await gate.wait()
                return CLIResult(exitCode: 0, stdout: "ok", stderr: "")
            }
            return CLIResult(exitCode: 0, stdout: "{}", stderr: "")
        }

        let store = RulesStore(
            service: NukeroService(executor: mockCli),
            onToast: { _, _ in },
            onRefreshStatus: {}
        )
        store.addDomain(input: "claude.ai", action: .proxy)
        let initialSnapshot = store.rules
        XCTAssertTrue(store.hasUnappliedChanges)

        let applyTask = Task {
            await store.applyChanges()
        }
        await gate.waitUntilArrived()

        // User adds another domain while rules apply --stdin is still running
        store.addDomain(input: "midflight.example.com", action: .direct)
        XCTAssertEqual(store.rules.domains.count, 2)

        await gate.open()
        await applyTask.value

        XCTAssertEqual(appliedPayloads.value.count, 1)
        XCTAssertEqual(appliedPayloads.value.first, initialSnapshot)
        XCTAssertEqual(store.lastAppliedRules, initialSnapshot)
        XCTAssertTrue(store.hasUnappliedChanges, "Mid-flight edits must remain marked as unapplied")

        // Second apply without mid-flight edits marks everything clean
        let secondSnapshot = store.rules
        await store.applyChanges()
        XCTAssertEqual(store.lastAppliedRules, secondSnapshot)
        XCTAssertFalse(store.hasUnappliedChanges)
    }

    @MainActor
    func testPhase4BDomainRulesServerProtocolLanAllowAndNotificationSafety() async throws {
        // 1. Leading-dot TLD rules (.ru, .by, .su, .рф, .xn--p1ai) allowed; invalid leading-dot multi-label rejected
        XCTAssertTrue(NukeroViewModel.isValidDomainHost(".ru"))
        XCTAssertTrue(NukeroViewModel.isValidDomainHost(".by"))
        XCTAssertTrue(NukeroViewModel.isValidDomainHost(".su"))
        XCTAssertTrue(NukeroViewModel.isValidDomainHost(".рф"))
        XCTAssertTrue(NukeroViewModel.isValidDomainHost(".xn--p1ai"))
        XCTAssertFalse(NukeroViewModel.isValidDomainHost(".example.com"))
        XCTAssertFalse(NukeroViewModel.isValidDomainHost(".123"))
        XCTAssertFalse(NukeroViewModel.isValidDomainHost(".a"))

        // 2. Compound public suffixes in rootDomain
        XCTAssertNil(NukeroViewModel.rootDomain(from: ".ru"))
        XCTAssertNil(NukeroViewModel.rootDomain(from: "bbc.co.uk"))
        XCTAssertEqual(NukeroViewModel.rootDomain(from: "news.bbc.co.uk"), "bbc.co.uk")
        XCTAssertNil(NukeroViewModel.rootDomain(from: "example.org.ru"))
        XCTAssertEqual(NukeroViewModel.rootDomain(from: "sub.example.org.ru"), "example.org.ru")
        XCTAssertEqual(NukeroViewModel.rootDomain(from: "mail.ya.ru"), "ya.ru")

        // 3. ServerProfile protocol & TLS flags + VlessPreviewParser port & insecure/pin checks
        let trojanJson = """
        {
          "id": "srv-1",
          "name": "Trojan Edge",
          "protocol": "trojan",
          "host": "203.0.113.20",
          "port": 443,
          "transport": "tcp",
          "security": "tls",
          "tlsInsecureIgnored": true,
          "isActive": false
        }
        """
        let decodedSrv = try JSONDecoder().decode(ServerProfile.self, from: Data(trojanJson.utf8))
        XCTAssertEqual(decodedSrv.protocol.uppercased(), "TROJAN")
        XCTAssertTrue(decodedSrv.tlsInsecureIgnored)
        XCTAssertFalse(decodedSrv.tlsPinned)

        let previewRes = VlessPreviewParser.parse(
            uri: "vless://11111111-1111-4111-8111-111111111111@203.0.113.11:443?security=tls&allowInsecure=1#Warn"
        )
        if case .success(let parsed) = previewRes {
            XCTAssertTrue(parsed.insecureRequested)
            XCTAssertFalse(parsed.pinned)
            XCTAssertEqual(parsed.protocol, "vless")
        } else {
            XCTFail("Expected valid VLESS URI preview")
        }

        let badPortJson = #"{"outbounds":[{"protocol":"vmess","settings":{"vnext":[{"address":"203.0.113.10","port":70000}]}}]}"#
        if case .success = VlessPreviewParser.parse(uri: badPortJson) {
            XCTFail("Expected out-of-range port 70000 to be rejected")
        }

        // 4. LanAllowController.addHost returns false on CLI failure so UI fields stay intact
        let failingExec = ClosureCLIExecutor { _, _, _ in
            CLIResult(exitCode: 1, stdout: "", stderr: "apply failed")
        }
        let lanCtrl = LanAllowController(service: NukeroService(executor: failingExec), onToast: { _, _ in })
        let addedOnFail = await lanCtrl.addHost(ip: "192.168.1.50", label: "NAS")
        XCTAssertFalse(addedOnFail)

        // 5. Notification center guard never crashes under swift test / XCTest
        XCTAssertFalse(NukeroService.canUseUserNotificationCenter)
        NukeroService.shared.sendUserNotification(title: "Test", message: "Safe under XCTest")
    }
}
