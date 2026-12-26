import CoreRuntime
import Foundation
import NukeroSchema
import XCTest

/// Architectural and safety contracts enforced on every `swift test` run.
final class ContractTests: XCTestCase {
    private var packageRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // ContractTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // app/NukeroApp
    }

    private var repoRoot: URL {
        packageRoot
            .deletingLastPathComponent() // app
            .deletingLastPathComponent() // repo root
    }

    /// `--help` of every documented command prints its own usage and changes nothing.
    func testEveryCLICommandAnswersHelp() throws {
        let cli = Bundle(for: Self.self).bundleURL.deletingLastPathComponent().appendingPathComponent("nukero-cli").path
        try XCTSkipUnless(FileManager.default.isExecutableFile(atPath: cli), "nukero-cli is not built next to the tests")
        let runner = BoundedProcess()
        for command in ["status", "test", "on", "off", "pause", "dns-sync", "resume-if-expired", "failover", "lan",
                        "reference", "rules", "explain", "logs", "server", "backup", "run", "shell", "watch"] {
            for flag in ["--help", "-h"] {
                let out = runner.run(cli, [command, flag], timeout: 10)
                XCTAssertEqual(out.status, 0, "\(command) \(flag): \(out.stderr)")
                XCTAssertTrue(out.stdout.hasPrefix("Usage: nukero \(command)"), "\(command) \(flag): \(out.stdout)")
                XCTAssertFalse(out.stdout.contains(flag), "\(command) \(flag) echoes the flag: \(out.stdout)")
            }
        }
        let unknown = runner.run(cli, ["backup", "bogus"], timeout: 10)
        XCTAssertEqual(unknown.status, 2)
        XCTAssertTrue((unknown.stdout + unknown.stderr).contains("<export|restore>"), unknown.stderr)
    }

    func testTargetDependencyGraphBoundaries() throws {
        let scratch = FileManager.default.temporaryDirectory
            .appendingPathComponent("nukero-dump-\(UUID().uuidString)", isDirectory: true)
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

        XCTAssertEqual(deps(of: "NukeroSchema"), [], "NukeroSchema must have zero dependencies")
        XCTAssertEqual(deps(of: "NukeroApp"), ["NukeroSchema"], "NukeroApp must depend ONLY on NukeroSchema")
        XCTAssertEqual(deps(of: "NetWatchCore"), ["NukeroSchema", "CoreRuntime"], "NetWatchCore must depend ONLY on NukeroSchema and CoreRuntime")
        XCTAssertEqual(deps(of: "BypassProbeCore"), ["NukeroSchema", "CoreRuntime"], "BypassProbeCore must depend ONLY on NukeroSchema and CoreRuntime")
        XCTAssertEqual(deps(of: "NukeroProbe"), ["NukeroSchema", "CoreRuntime", "BypassProbeCore"], "NukeroProbe must depend ONLY on NukeroSchema, CoreRuntime, and BypassProbeCore")
        XCTAssertEqual(deps(of: "RoutingCore"), ["NukeroSchema", "CoreRuntime", "SysNetCore", "StateCore"])
        XCTAssertEqual(deps(of: "LanCore"), ["NukeroSchema", "CoreRuntime", "SysNetCore", "BypassProbeCore", "StateCore"])
        XCTAssertEqual(deps(of: "ServerCore"), ["NukeroSchema", "CoreRuntime", "SysNetCore", "BypassProbeCore", "StateCore", "RoutingCore", "CZlib"])
        XCTAssertEqual(deps(of: "LifecycleCore"), ["NukeroSchema", "CoreRuntime", "SysNetCore", "BypassProbeCore", "StateCore", "RoutingCore", "ServerCore"])
        XCTAssertEqual(deps(of: "SandboxCore"), ["NukeroSchema", "CoreRuntime", "SysNetCore", "StateCore", "LanCore"])
        XCTAssertEqual(deps(of: "DiagnosticsCore"), ["NukeroSchema", "CoreRuntime", "SysNetCore", "StateCore", "NetWatchCore", "LanCore", "SandboxCore"])
        XCTAssertEqual(deps(of: "NukeroNetWatch"), ["NukeroSchema", "CoreRuntime", "NetWatchCore", "SysNetCore", "ServerCore", "LifecycleCore"])
    }

    func testVersionMatchesRootVersionFile() throws {
        let versionPath = repoRoot.appendingPathComponent("VERSION")
        let rootVersion = try String(contentsOf: versionPath, encoding: .utf8)
            .trimmingCharacters(in: .whitespacesAndNewlines)
        XCTAssertEqual(NukeroVersion.current, rootVersion, "NukeroVersion.current must match root VERSION")
    }

    func testCoreTargetsForbidUnsafeConstructs() throws {
        let coreDirs = [
            "Sources/NukeroSchema",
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
            "Sources/NukeroCLI",
            "Sources/NukeroNetWatch",
            "Sources/NukeroProbe",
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
            let files = (fm.enumerator(at: dirURL, includingPropertiesForKeys: nil)?.allObjects as? [URL] ?? [])
                .filter { $0.pathExtension == "swift" }
            XCTAssertFalse(files.isEmpty, "\(rel) has no Swift sources: a renamed target would go unchecked")
            for fileURL in files {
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

    /// App UI uses Sakuga controls, and every sheet/popover gets its own Sakuga stage
    /// (`sakugaSheet` / `sakugaPopover`): a raw `.sheet(` inherits the parent's effects engine
    /// without its coordinate space, so effects land in the wrong place.
    func testAppUIUsesSakugaControlsAndPresentations() throws {
        let appRoot = packageRoot.appendingPathComponent("Sources/NukeroApp")
        let forbidden: [(pattern: String, why: String)] = [
            (#"\.sheet\("#, "use .sakugaSheet("),
            (#"\.popover\("#, "use .sakugaPopover("),
            (#"(?<![A-Za-z])Picker\("#, "use SakugaDropdown / SakugaSegmented"),
            (#"(?<![A-Za-z])Stepper\("#, "use SakugaStepper"),
            (#"\.roundedBorder"#, "use SakugaField"),
            (#"(?<![A-Za-z.])Menu\s*[({]"#, "use SakugaMenuButton"),
            (#"\.contextMenu\s*[({]"#, "use .sakugaContextMenu (a native NSMenu ignores the Sakuga row styles)"),
        ]
        let regexes = try forbidden.map { (try NSRegularExpression(pattern: $0.pattern), $0.why) }
        var hits: [String] = []
        let fm = FileManager.default
        guard let enumerator = fm.enumerator(at: appRoot, includingPropertiesForKeys: nil) else {
            return XCTFail("no app sources at \(appRoot.path)")
        }
        for case let fileURL as URL in enumerator where fileURL.pathExtension == "swift" {
            if fileURL.path.contains("/Views/Sakuga/") { continue }
            let text = try String(contentsOf: fileURL, encoding: .utf8)
            for (index, rawLine) in text.components(separatedBy: "\n").enumerated() {
                let line = rawLine.components(separatedBy: "//").first ?? rawLine
                for (regex, why) in regexes
                where regex.firstMatch(in: line, range: NSRange(line.startIndex..., in: line)) != nil {
                    hits.append("\(fileURL.lastPathComponent):\(index + 1) — \(why)")
                }
            }
        }
        XCTAssertTrue(hits.isEmpty, "native controls or unwrapped presentations in app UI:\n" + hits.joined(separator: "\n"))
    }

    func testNetWatchDoesNotSpawnCLIProcess() throws {
        let netwatchMain = packageRoot.appendingPathComponent("Sources/NukeroNetWatch/main.swift")
        let source = try String(contentsOf: netwatchMain, encoding: .utf8)
        let codeOnly = source
            .components(separatedBy: .newlines)
            .map { $0.components(separatedBy: "//").first ?? $0 }
            .joined(separator: "\n")
        XCTAssertFalse(codeOnly.contains("/usr/local/bin/nukero"), "NukeroNetWatch must call LifecycleCore/ServerCore directly (ADR 0003)")
        XCTAssertTrue(codeOnly.contains("LifecycleController.turnOn"), "NukeroNetWatch must invoke LifecycleController directly")
        XCTAssertTrue(codeOnly.contains("ServerCommands.activateServer"), "NukeroNetWatch must invoke ServerCommands directly")
    }

    /// Background subscription downloads must never run on `syncQueue`: failover ticks and wake recovery share it.
    func testNetWatchRefreshesSubscriptionsOffSyncQueue() throws {
        let source = try String(
            contentsOf: packageRoot.appendingPathComponent("Sources/NukeroNetWatch/main.swift"),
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
}
