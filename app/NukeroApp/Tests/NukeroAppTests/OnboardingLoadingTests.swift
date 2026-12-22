import XCTest
@testable import NukeroApp

final class OnboardingLoadingTests: XCTestCase {
    private actor SlowList: PrivilegedBackendTransport {
        nonisolated var transportKind: PrivilegedBackendTransportKind { .xpcHelper }
        private(set) var listCalls = 0
        func execute(arguments: [String], stdinData: Data?, timeout: TimeInterval) async -> CLIResult {
            guard arguments.contains("list") else { return CLIResult(exitCode: 0, stdout: "[]", stderr: "") }
            listCalls += 1
            try? await Task.sleep(for: .milliseconds(100))
            let response = """
            [{"id":"known","name":"Example","protocol":"vless","host":"203.0.113.1","port":443,"transport":"tcp","security":"tls"}]
            """
            return CLIResult(exitCode: 0, stdout: response, stderr: "")
        }
    }

    @MainActor func testOnboardingCanJoinSlowStartupLoad() async {
        let transport = SlowList()
        let controller = ServerFailoverController(
            service: NukeroService(executor: transport),
            onToast: { _, _ in }, onAdvanceEpoch: { 0 }, onCurrentEpoch: { 0 },
            onRefreshStatus: { _, _ in }, onReloadRules: {},
            onNeedEnvSnapshot: {
                .init(isProtectionActive: false, isTogglingPower: false, isTogglingPause: false,
                      isUpdatingApp: false, wakeGraceUntil: nil)
            }
        )
        let launch = Task { await controller.loadServers() }
        for _ in 0..<100 where !controller.isLoadingServers { await Task.yield() }
        if controller.servers.isEmpty { await controller.loadServers() }
        XCTAssertFalse(OnboardingPolicy.shouldShow(completed: false, backendInstalled: true,
                                                   serversEmpty: controller.servers.isEmpty))
        await launch.value
        let calls = await transport.listCalls
        XCTAssertEqual(calls, 1)
    }
}
