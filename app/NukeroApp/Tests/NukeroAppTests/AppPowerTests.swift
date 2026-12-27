import XCTest
@testable import NukeroApp

extension NukeroAppTests {
    @MainActor
    func testViewModelPreservesProtectionStateOnTransientErrorAndUsesRealStatusAfterTurnOn() async {
        let activeJson = """
        {
          "isProtectionOn": true,
          "pfActive": true,
          "utunActive": true,
          "coresAlive": true,
          "netwatchActive": true,
          "captivePauseActive": false,
          "pfEnabled": true,
          "pfRulesCount": 14,
          "pfBlockedPackets": 0,
          "xrayRunning": {"running": true, "pid": 100, "gid": "889", "user": "_nukero_proxy"},
          "singboxRunning": {"running": true, "pid": 101, "gid": 890, "user": "root"},
          "utunInterface": "utun99",
          "exitIp": "203.0.113.42"
        }
        """
        let recoveringJson = """
        {
          "isProtectionOn": false,
          "pfActive": true,
          "utunActive": false,
          "coresAlive": false,
          "netwatchActive": true,
          "captivePauseActive": false,
          "pfEnabled": true,
          "pfRulesCount": 14,
          "pfBlockedPackets": 0,
          "xrayRunning": {"running": false, "pid": null, "gid": null, "user": null},
          "singboxRunning": {"running": false, "pid": null, "gid": null, "user": null},
          "utunInterface": null
        }
        """

        let powerCommand = LockedValue<[String]>([])
        let stateBox = LockedValue<String>(activeJson)
        let shouldFailStatus = LockedValue<Bool>(false)

        let mockCli = ClosureCLIExecutor { args, _, _ in
            if args.first == "status" {
                if shouldFailStatus.value {
                    return CLIResult(exitCode: -2, stdout: "", stderr: "Команда превысила таймаут (10с)")
                }
                return CLIResult(exitCode: 0, stdout: stateBox.value, stderr: "")
            }
            if args.first == "on" || args.first == "off" {
                powerCommand.value = args
                return CLIResult(exitCode: 0, stdout: "ok", stderr: "")
            }
            return CLIResult(exitCode: 0, stdout: "", stderr: "")
        }

        let vm = NukeroViewModel(service: NukeroService(executor: mockCli), startBackgroundTasks: false)

        // 1. Refresh into active state, then trigger transient CLI error -> must NOT reset to .off
        await vm.refreshStatus(fast: false)
        XCTAssertEqual(vm.protectionState, .on(exitIP: .resolved("203.0.113.42")))

        shouldFailStatus.value = true
        await vm.refreshStatus(fast: true)
        XCTAssertEqual(vm.protectionState, .on(exitIP: .resolved("203.0.113.42")))
        XCTAssertNotNil(vm.statusError)

        // 2. Turn off cleanly, then turn on when backend reports PF armed + cores down -> .tunnelRecovering (not unconditional .on)
        shouldFailStatus.value = false
        stateBox.value = activeJson.replacingOccurrences(of: "\"isProtectionOn\": true", with: "\"isProtectionOn\": false")
            .replacingOccurrences(of: "\"pfEnabled\": true", with: "\"pfEnabled\": false")
            .replacingOccurrences(of: "\"pfRulesCount\": 14", with: "\"pfRulesCount\": 0")
        await vm.refreshStatus(fast: true)
        XCTAssertEqual(vm.protectionState, .off)

        stateBox.value = recoveringJson
        await vm.toggleProtection()
        XCTAssertEqual(vm.protectionState, .tunnelRecovering)

        // Replaying onboarding while recovering must never disarm PF.
        powerCommand.value = []
        await vm.enableProtection()
        XCTAssertEqual(powerCommand.value, ["on"])
        XCTAssertFalse(vm.isProtectionActive)
        stateBox.value = activeJson
        await vm.enableProtection()
        XCTAssertTrue(vm.isProtectionActive)
    }
}
