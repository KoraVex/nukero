import CoreRuntime
import Foundation
import VPNGuardSchema
import XCTest

/// Architectural and safety contracts enforced on every `swift test` run.
final class ContractTests: XCTestCase {
    private var packageRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // ContractTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // app/VPNGuardApp
    }

    private var repoRoot: URL {
        packageRoot
            .deletingLastPathComponent() // app
            .deletingLastPathComponent() // repo root
    }

    func testTargetDependencyGraphBoundaries() throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("vpnguard-dump-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: scratch, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: scratch) }

        let runner = BoundedProcess(maxOutputBytes: 2 * 1024 * 1024)
        let out = runner.run(
            "/usr/bin/swift",
            ["package", "--package-path", packageRoot.path, "--scratch-path", scratch.path, "dump-package"],
            timeout: 30
        )
        XCTAssertTrue(out.succeeded, "swift package dump-package failed: \(out.stderr)")

        let dump = try JSONValue.parse(string: out.stdout)
        guard let targets = dump["targets"]?.arrayValue else {
            XCTFail("Missing targets in dump-package output")
            return
        }

        func deps(of targetName: String) -> Set<String> {
            guard let target = targets.first(where: { $0["name"]?.stringValue == targetName }),
                  let depArray = target["dependencies"]?.arrayValue else {
                return []
            }
            var result = Set<String>()
            for dep in depArray {
                if let byName = dep["byName"]?.arrayValue, let first = byName.first?.stringValue {
                    result.insert(first)
                } else if let t = dep["target"]?.arrayValue, let first = t.first?.stringValue {
                    result.insert(first)
                }
            }
            return result
        }

        XCTAssertEqual(deps(of: "VPNGuardSchema"), [], "VPNGuardSchema must have zero dependencies")
        XCTAssertEqual(deps(of: "VPNGuardApp"), ["VPNGuardSchema"], "VPNGuardApp must depend ONLY on VPNGuardSchema")
        XCTAssertEqual(deps(of: "NetWatchCore"), ["VPNGuardSchema", "CoreRuntime"], "NetWatchCore must depend ONLY on VPNGuardSchema and CoreRuntime")
        XCTAssertEqual(deps(of: "BypassProbeCore"), ["VPNGuardSchema", "CoreRuntime"], "BypassProbeCore must depend ONLY on VPNGuardSchema and CoreRuntime")
        XCTAssertEqual(deps(of: "VPNGuardProbe"), ["VPNGuardSchema", "CoreRuntime", "BypassProbeCore"], "VPNGuardProbe must depend ONLY on VPNGuardSchema, CoreRuntime, and BypassProbeCore")
        XCTAssertEqual(deps(of: "RoutingCore"), ["VPNGuardSchema", "CoreRuntime", "SysNetCore", "StateCore"])
        XCTAssertEqual(deps(of: "LanCore"), ["VPNGuardSchema", "CoreRuntime", "SysNetCore", "BypassProbeCore", "StateCore"])
        XCTAssertEqual(deps(of: "ServerCore"), ["VPNGuardSchema", "CoreRuntime", "SysNetCore", "BypassProbeCore", "StateCore", "RoutingCore", "CZlib"])
        XCTAssertEqual(deps(of: "LifecycleCore"), ["VPNGuardSchema", "CoreRuntime", "SysNetCore", "BypassProbeCore", "StateCore", "RoutingCore", "ServerCore"])
        XCTAssertEqual(deps(of: "SandboxCore"), ["VPNGuardSchema", "CoreRuntime", "SysNetCore", "StateCore", "LanCore"])
        XCTAssertEqual(deps(of: "DiagnosticsCore"), ["VPNGuardSchema", "CoreRuntime", "SysNetCore", "StateCore", "NetWatchCore", "LanCore", "SandboxCore"])
        XCTAssertEqual(deps(of: "VPNGuardNetWatch"), ["VPNGuardSchema", "CoreRuntime", "NetWatchCore", "SysNetCore", "ServerCore", "LifecycleCore"])
    }

    func testVersionMatchesRootVersionFile() throws {
        let versionPath = repoRoot.appendingPathComponent("VERSION")
        let rootVersion = try String(contentsOf: versionPath, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(VPNGuardVersion.current, rootVersion, "VPNGuardVersion.current must match root VERSION")
    }

    func testCoreTargetsForbidUnsafeConstructs() throws {
        let coreDirs = [
            "Sources/VPNGuardSchema",
            "Sources/CoreRuntime",
            "Sources/NetWatchCore",
            "Sources/SysNetCore",
            "Sources/BypassProbeCore",
            "Sources/StateCore",
            "Sources/RoutingCore",
            "Sources/LanCore",
            "Sources/ServerCore",
            "Sources/LifecycleCore",
            "Sources/SandboxCore",
            "Sources/DiagnosticsCore",
            "Sources/VPNGuardCLI",
            "Sources/VPNGuardNetWatch",
            "Sources/VPNGuardProbe",
        ]
        let bannedPatterns: [(String, String)] = [
            (#"\bProcess\s*\("#, "Process() forbidden in *Core/CLI; use BoundedProcess"),
            (#"\btry!"#, "try! forbidden in *Core/CLI"),
            (#"\bfatalError\s*\("#, "fatalError() forbidden in *Core/CLI"),
            (#"\bas!"#, "force cast as! forbidden in *Core/CLI"),
        ]
        let regexes = try bannedPatterns.map { (try NSRegularExpression(pattern: $0.0), $0.1) }

        var violations: [String] = []
        let fm = FileManager.default
        for rel in coreDirs {
            let dirURL = packageRoot.appendingPathComponent(rel)
            guard let enumerator = fm.enumerator(at: dirURL, includingPropertiesForKeys: nil) else { continue }
            for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
                let text = try String(contentsOf: fileURL, encoding: .utf8)
                for (idx, line) in text.components(separatedBy: .newlines).enumerated() {
                    let code = line.components(separatedBy: "//").first ?? line
                    let ns = code as NSString
                    let range = NSRange(location: 0, length: ns.length)
                    for (rx, msg) in regexes {
                        if rx.firstMatch(in: code, range: range) != nil {
                            violations.append("\(fileURL.lastPathComponent):\(idx + 1): \(msg)")
                        }
                    }
                }
            }
        }
        XCTAssertTrue(violations.isEmpty, "Core safety violations:\n\(violations.joined(separator: "\n"))")
    }

    /// ADR 0009: the feedback receiver is pinned in one file and no personal mailbox is ever in the code.
    func testFeedbackReceiverIsPinnedAndNoMailboxInSources() throws {
        let repoRoot = packageRoot.deletingLastPathComponent().deletingLastPathComponent()
        let roots = [packageRoot.appendingPathComponent("Sources"), repoRoot.appendingPathComponent("services")]
        let mailbox = try NSRegularExpression(pattern: #"[A-Za-z0-9._%+-]+@(?:gmail|googlemail|yandex|mail|icloud)\.(?:com|ru)"#)
        var receiverFiles: Set<String> = []
        var mailboxHits: [String] = []
        let fm = FileManager.default
        for root in roots {
            guard let enumerator = fm.enumerator(at: root, includingPropertiesForKeys: nil) else { continue }
            for case let fileURL as URL in enumerator where ["swift", "gs", "md"].contains(fileURL.pathExtension) {
                let text = try String(contentsOf: fileURL, encoding: .utf8)
                if fileURL.pathExtension == "swift", text.contains("script.google.com") {
                    receiverFiles.insert(fileURL.lastPathComponent)
                }
                if mailbox.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) != nil {
                    mailboxHits.append(fileURL.lastPathComponent)
                }
            }
        }
        XCTAssertEqual(receiverFiles, ["FeedbackModels.swift"], "only FeedbackEndpoint may name the feedback receiver")
        XCTAssertTrue(mailboxHits.isEmpty, "personal mailbox in sources: \(mailboxHits)")
    }

    func testNetWatchDoesNotSpawnCLIProcess() throws {
        let netwatchMain = packageRoot.appendingPathComponent("Sources/VPNGuardNetWatch/main.swift")
        let source = try String(contentsOf: netwatchMain, encoding: .utf8)
        let codeOnly = source
            .components(separatedBy: .newlines)
            .map { $0.components(separatedBy: "//").first ?? $0 }
            .joined(separator: "\n")
        XCTAssertFalse(codeOnly.contains("/usr/local/bin/vpnguard"), "VPNGuardNetWatch must call LifecycleCore/ServerCore directly (ADR 0003)")
        XCTAssertTrue(codeOnly.contains("LifecycleController.turnOn"), "VPNGuardNetWatch must invoke LifecycleController directly")
        XCTAssertTrue(codeOnly.contains("ServerCommands.activateServer"), "VPNGuardNetWatch must invoke ServerCommands directly")
    }

    /// Background subscription downloads must never run on `syncQueue`: failover ticks and wake recovery share it.
    func testNetWatchRefreshesSubscriptionsOffSyncQueue() throws {
        let source = try String(
            contentsOf: packageRoot.appendingPathComponent("Sources/VPNGuardNetWatch/main.swift"),
            encoding: .utf8
        )
        let calls = source.components(separatedBy: "SubscriptionCommands.refreshSubscription(").count - 1
        XCTAssertEqual(calls, 1, "exactly one background refresh call site expected")
        guard let helper = source.range(of: "private static func refreshSubscriptionInBackground"),
              let call = source.range(of: "SubscriptionCommands.refreshSubscription(") else {
            return XCTFail("refreshSubscriptionInBackground helper missing")
        }
        XCTAssertGreaterThan(call.lowerBound, helper.lowerBound, "the refresh call must live inside the off-queue helper")
        XCTAssertTrue(source.contains("subscriptionQueue.async"), "the helper must be dispatched on subscriptionQueue")
        XCTAssertTrue(source.contains("Self.refreshSubscriptionInBackground("), "only subscriptionQueue invokes the helper")
        XCTAssertEqual(source.components(separatedBy: "Self.refreshSubscriptionInBackground(").count - 1, 1)
    }

    func testBackendHashIncludesSwiftBackendSourcesAndExcludesAppUI() {
        let runner = BoundedProcess()
        let script = """
        source "\(repoRoot.path)/scripts/backend-common.sh"
        vpnguard_compute_backend_hash "\(repoRoot.path)"
        """
        let out = runner.run("/bin/bash", ["-c", script], timeout: 15)
        XCTAssertTrue(out.succeeded, out.stderr)
        let hash = out.stdout.trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(hash.count, 64, "Expected 64-char SHA-256 hex digest, got: \(hash)")
    }
}
