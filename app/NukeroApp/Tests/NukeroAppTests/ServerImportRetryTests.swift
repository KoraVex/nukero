import Foundation
import XCTest
@testable import NukeroApp

@MainActor
final class ServerImportRetryTests: XCTestCase {
    func testRetryReusesProfileOnlyForUnchangedInput() async throws {
        let imports = LockedCounter()
        let activations = LockedCounter()
        let profile = """
        {"id":"n1","name":"Home","protocol":"amneziawg","host":"203.0.113.7",
         "port":51820,"transport":"udp","security":"awg","isActive":false,"engine":"awg"}
        """
        let cli = ClosureCLIExecutor { args, _, _ in
            switch args {
            case ["server", "import", "--stdin"]:
                imports.increment()
                return CLIResult(exitCode: 0, stdout: """
                {"status":"ok","detectedFormat":"awg-conf","server":\(profile)}
                """, stderr: "")
            case ["server", "activate", "--stdin"]:
                activations.increment()
                return CLIResult(exitCode: activations.value == 1 ? 1 : 0, stdout: "", stderr: "")
            case ["server", "list", "--json"]:
                return CLIResult(exitCode: 0, stdout: "[\(profile)]", stderr: "")
            default:
                return CLIResult(exitCode: 1, stdout: "", stderr: "")
            }
        }
        let vm = NukeroViewModel(service: NukeroService(executor: cli), startBackgroundTasks: false)
        let retry = ServerImportRetry()
        let controller = try XCTUnwrap(vm.serverFailoverController)
        let first = await retry.connect(text: "[Interface]", name: nil, controller: controller)
        XCTAssertFalse(first)
        let second = await retry.connect(text: "[Interface]", name: nil, controller: controller)
        XCTAssertTrue(second)
        XCTAssertEqual(imports.value, 1)
        XCTAssertEqual(activations.value, 2)
        _ = await retry.connect(text: "[Interface]", name: "New", controller: controller)
        XCTAssertEqual(imports.value, 2)
    }

    /// Another activation is running, so `activateServer` refuses before it reloads the server list.
    func testRetryAfterRefusedActivationDoesNotImportTwice() async throws {
        let imports = LockedCounter()
        let profile = """
        {"id":"n1","name":"Home","protocol":"amneziawg","host":"203.0.113.7",
         "port":51820,"transport":"udp","security":"awg","isActive":false,"engine":"awg"}
        """
        let cli = ClosureCLIExecutor { args, _, _ in
            switch args {
            case ["server", "import", "--stdin"]:
                imports.increment()
                return CLIResult(exitCode: 0, stdout: """
                {"status":"ok","detectedFormat":"awg-conf","server":\(profile)}
                """, stderr: "")
            case ["server", "activate", "--stdin"]:
                return CLIResult(exitCode: 0, stdout: "", stderr: "")
            case ["server", "list", "--json"]:
                return CLIResult(exitCode: 0, stdout: "[\(profile)]", stderr: "")
            default:
                return CLIResult(exitCode: 1, stdout: "", stderr: "")
            }
        }
        let vm = NukeroViewModel(service: NukeroService(executor: cli), startBackgroundTasks: false)
        let retry = ServerImportRetry()
        let controller = try XCTUnwrap(vm.serverFailoverController)
        controller.activatingServerId = "other"
        let refused = await retry.connect(text: "[Interface]", name: nil, controller: controller)
        XCTAssertFalse(refused)
        XCTAssertEqual(controller.servers.map(\.id), ["n1"])
        controller.activatingServerId = nil
        let retried = await retry.connect(text: "[Interface]", name: nil, controller: controller)
        XCTAssertTrue(retried)
        XCTAssertEqual(imports.value, 1)
    }

    func testLoadingExpiredSubscriptionDoesNotStartARefresh() async {
        let refreshes = LockedCounter()
        let cli = ClosureCLIExecutor { args, _, _ in
            if args.starts(with: ["server", "sub-refresh"]) { refreshes.increment() }
            let data = args.starts(with: ["server", "sub-list"]) ? """
            [{"id":"s1","name":"Test","urlHost":"example.com","updatedAt":1,
              "updateIntervalHours":1,"serverCount":1,"sendHwid":false,"userAgent":"nukero"}]
            """ : "[]"
            return CLIResult(exitCode: 0, stdout: data, stderr: "")
        }
        let vm = NukeroViewModel(service: NukeroService(executor: cli), startBackgroundTasks: false)
        await vm.loadServers(force: true)
        XCTAssertEqual(vm.subscriptions.first?.id, "s1")
        await vm.loadServers(force: true)
        XCTAssertEqual(refreshes.value, 0)
        _ = await vm.refreshSubscription(id: "s1")
        XCTAssertEqual(refreshes.value, 1)
    }
}
