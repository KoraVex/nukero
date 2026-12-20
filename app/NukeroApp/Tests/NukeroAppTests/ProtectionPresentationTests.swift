import XCTest
@testable import NukeroApp

@MainActor
final class ProtectionPresentationTests: XCTestCase {
    private let ready = """
    {"isProtectionOn":true,"pfActive":true,"pfEnabled":true,"pfRulesCount":4,"pfBlockedPackets":0,
    "utunActive":true,"utunInterface":"utun99","coresAlive":true,"xrayRunning":{"running":true},
    "singboxRunning":{"running":true},"activeServerId":"one","exitIp":"203.0.113.1"}
    """

    func testFreshSnapshotKeepsOnlyExitFieldsAndLosesAuthorityOnError() async {
        let reply = LockedValue(ready)
        let executor = ClosureCLIExecutor { _, _, _ in
            CLIResult(exitCode: 0, stdout: reply.value, stderr: "")
        }
        let vm = NukeroViewModel(service: NukeroService(executor: executor), startBackgroundTasks: false)
        await vm.refreshStatus()
        XCTAssertTrue(vm.isProtectionActive)
        for flag in [false, true, false] {
            reply.value = ready.replacingOccurrences(of: #""exitIp":"203.0.113.1""#,
                with: #""networkWarnings":["warning"],"needsReconnect":"# + String(flag))
            await vm.refreshStatus(fast: flag)
            XCTAssertEqual(vm.status.exitIp, "203.0.113.1")
            XCTAssertEqual(vm.status.needsReconnect, flag)
            XCTAssertEqual(vm.status.networkWarnings, ["warning"])
        }
        reply.value = ready.replacingOccurrences(of: "{", with: #"{ "pfReadable":false,"#)
        await vm.refreshStatus()
        XCTAssertEqual(vm.presentation, .unknown)
        XCTAssertFalse(vm.isProtectionActive)
        reply.value = ""
        await vm.refreshStatus()
        XCTAssertNotNil(vm.statusError)
        XCTAssertFalse(vm.isProtectionActive)
        XCTAssertTrue(vm.status.isProtectionOn)
        XCTAssertEqual(MenuBarShieldIcon.state(for: vm), .error)
        reply.value = ready.replacingOccurrences(of: #""utunActive":true"#, with: #""utunActive":false"#)
        await vm.refreshStatus()
        XCTAssertTrue(vm.isTunnelRecovering)
        XCTAssertFalse(vm.isProtectionActive)
    }

    func testLateReplyCannotRestoreExitAfterShutdown() async {
        let gate = AsyncGate()
        let response = ready
        let executor = ClosureCLIExecutor { _, _, _ in
            await gate.wait()
            return CLIResult(exitCode: 0, stdout: response, stderr: "")
        }
        let vm = NukeroViewModel(service: NukeroService(executor: executor), startBackgroundTasks: false)
        let task = Task { await vm.refreshStatus() }
        await gate.waitUntilArrived()
        vm.stateEpoch &+= 1
        await gate.open()
        await task.value
        XCTAssertFalse(vm.isProtectionActive)
        XCTAssertNil(vm.status.exitIp)
    }
}
