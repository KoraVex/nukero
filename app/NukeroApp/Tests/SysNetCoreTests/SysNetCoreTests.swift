import XCTest
@testable import SysNetCore

/// Scripted `networksetup`/`ifconfig`/`pfctl`: per-service DNS state that `-setdnsservers` changes.
final class FakeSystem: CommandRunner, @unchecked Sendable {
    var ifconfigOutput = ""
    var serviceOrder = ""
    var dns: [String: [String]] = [:]
    var failRead: Set<String> = []
    var ignoreSet: Set<String> = []
    var failSet: Set<String> = []
    var pfctlResult = CommandOutput(status: 0, stdout: "")
    private(set) var calls: [[String]] = []

    func run(_ path: String, _ args: [String], timeout: TimeInterval) -> CommandOutput {
        calls.append([path] + args)
        switch path {
        case SystemDNS.ifconfig:
            return CommandOutput(status: 0, stdout: ifconfigOutput)
        case SystemDNS.networksetup:
            switch args.first {
            case "-listnetworkserviceorder":
                return CommandOutput(status: 0, stdout: serviceOrder)
            case "-getdnsservers":
                if failRead.contains(args[1]) { return CommandOutput(status: 1, stdout: "") }
                let servers = dns[args[1]] ?? []
                return CommandOutput(status: 0, stdout: servers.isEmpty ? "There aren't any DNS Servers set on \(args[1]).\n" : servers.joined(separator: "\n") + "\n")
            case "-setdnsservers":
                if ignoreSet.contains(args[1]) { return CommandOutput(status: 0, stdout: "") }
                if failSet.contains(args[1]) { return CommandOutput(status: 1, stdout: "", stderr: "denied") }
                dns[args[1]] = args[2] == "Empty" ? [] : Array(args.dropFirst(2))
                return CommandOutput(status: 0, stdout: "")
            default:
                return CommandOutput(status: 1, stdout: "")
            }
        case PFEgress.pfctl:
            return pfctlResult
        default:
            return CommandOutput(status: 0, stdout: "")
        }
    }

    var flushes: Int { calls.filter { $0.first == SystemDNS.dscacheutil }.count }
    var sets: [[String]] { calls.filter { $0.count > 1 && $0[1] == "-setdnsservers" } }
}

final class SysNetCoreTests: XCTestCase {
    static let ifconfig = """
    lo0: flags=8049<UP,LOOPBACK,RUNNING,MULTICAST> mtu 16384
    \tinet 127.0.0.1 netmask 0xff000000
    en0: flags=8863<UP,BROADCAST,SMART,RUNNING,SIMPLEX,MULTICAST> mtu 1500
    \tether 00:00:5e:00:53:01
    \tinet 192.168.1.20 netmask 0xffffff00 broadcast 192.168.1.255
    \tstatus: active
    en1: flags=8863<UP,BROADCAST,SMART,RUNNING,SIMPLEX,MULTICAST> mtu 1500
    \tstatus: inactive
    en5: flags=8863<UP> mtu 1500
    \tstatus: active
    utun99: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1500
    \tinet 172.19.0.1 --> 172.19.0.1 netmask 0xfffffffc
    bridge0: flags=8863<UP> mtu 1500
    \tstatus: active
    """

    static let serviceOrder = """
    An asterisk (*) denotes that a network service is disabled.
    (1) Wi-Fi
    (Hardware Port: Wi-Fi, Device: en0)

    (2) Thunderbolt Ethernet
    (Hardware Port: Thunderbolt Ethernet, Device: en1)

    (3) *USB LAN
    (Hardware Port: USB 10/100/1000 LAN, Device: en5)

    (4) iPhone USB
    (Hardware Port: iPhone USB, Device: en5)

    (5) Tailscale
    (Hardware Port: com.tailscale.ipn.macos, Device: )

    (6) Bluetooth PAN
    (Hardware Port: Bluetooth PAN, Device: en7)
    """

    var tmp: URL!

    override func setUpWithError() throws {
        tmp = FileManager.default.temporaryDirectory.appendingPathComponent("sysnet-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: tmp, withIntermediateDirectories: true)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmp)
    }

    func fake() -> FakeSystem {
        let sys = FakeSystem()
        sys.ifconfigOutput = Self.ifconfig
        sys.serviceOrder = Self.serviceOrder
        return sys
    }

    func dns(_ sys: FakeSystem) -> SystemDNS {
        SystemDNS(runner: sys, managedServer: "1.1.1.1", backupPath: tmp.appendingPathComponent("dns_backup.json").path)
    }

    func backup() throws -> [String: [String]] {
        let data = try Data(contentsOf: tmp.appendingPathComponent("dns_backup.json"))
        return try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: [String]])
    }

    // MARK: Parsing

    func testActiveInterfacesAreOnlyEnWithLinkOrIPv4() {
        XCTAssertEqual(SystemDNS.activeEnInterfaces(ifconfigOutput: Self.ifconfig), ["en0", "en5"])
    }

    func testHardwareServicesSkipDisabledAndNonEnDevices() {
        XCTAssertEqual(
            SystemDNS.hardwareServices(serviceOrderOutput: Self.serviceOrder, activeDevices: nil),
            ["Wi-Fi", "Thunderbolt Ethernet", "iPhone USB", "Bluetooth PAN"]
        )
        XCTAssertEqual(
            SystemDNS.hardwareServices(serviceOrderOutput: Self.serviceOrder, activeDevices: ["en0", "en5"]),
            ["Wi-Fi", "iPhone USB"]
        )
    }

    func testDNSServersOutput() {
        XCTAssertEqual(SystemDNS.dnsServers(getOutput: "There aren't any DNS Servers set on Wi-Fi.\n"), [])
        XCTAssertEqual(SystemDNS.dnsServers(getOutput: "192.168.1.1\n 9.9.9.9 \n\n"), ["192.168.1.1", "9.9.9.9"])
    }

    // MARK: sync / restore

    func testSyncBacksUpOriginalsAndPointsActiveServicesAtManagedResolver() throws {
        let sys = fake()
        sys.dns = ["Wi-Fi": ["192.168.1.1"], "iPhone USB": [], "Thunderbolt Ethernet": ["10.0.0.1"]]
        let outcome = dns(sys).sync()
        XCTAssertTrue(outcome.ok)
        XCTAssertEqual(outcome.changedServices, ["Wi-Fi", "iPhone USB"])
        XCTAssertEqual(outcome.message, "Synced DNS (1.1.1.1) on: Wi-Fi, iPhone USB")
        XCTAssertEqual(sys.dns["Wi-Fi"], ["1.1.1.1"])
        XCTAssertEqual(sys.dns["Thunderbolt Ethernet"], ["10.0.0.1"], "inactive services are left alone")
        XCTAssertEqual(try backup(), ["Wi-Fi": ["192.168.1.1"], "iPhone USB": []])
        XCTAssertEqual(sys.flushes, 1)
        let mode = try FileManager.default.attributesOfItem(atPath: tmp.appendingPathComponent("dns_backup.json").path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o644)
    }

    func testSyncNeverOverwritesBackupOrSavesOurOwnResolverAndFlushesOnlyOnChange() throws {
        let sys = fake()
        sys.dns = ["Wi-Fi": ["192.168.1.1"], "iPhone USB": ["172.19.0.2"]]
        _ = dns(sys).sync()
        sys.dns["Wi-Fi"] = ["8.8.8.8"] // DHCP pushed something new while we are on
        let second = dns(sys).sync()
        XCTAssertEqual(try backup(), ["Wi-Fi": ["192.168.1.1"]], "first original wins; 172.19.0.2 is never an original")
        XCTAssertEqual(second.changedServices, ["Wi-Fi"])
        let third = dns(sys).sync()
        XCTAssertEqual(third.message, "Synced DNS (1.1.1.1) on: all services up to date")
        XCTAssertEqual(sys.flushes, 2)
    }

    func testReadFailureAbortsBeforeFirstWrite() {
        let sys = fake()
        sys.failRead = ["iPhone USB"]
        XCTAssertFalse(dns(sys).sync().ok)
        XCTAssertTrue(sys.sets.isEmpty)
    }

    func testCorruptBackupIsPreserved() throws {
        let sys = fake()
        let file = tmp.appendingPathComponent("dns_backup.json")
        let bytes = Data(#"{"Wi-Fi":123}"#.utf8)
        try bytes.write(to: file)
        XCTAssertFalse(dns(sys).sync().ok)
        XCTAssertFalse(dns(sys).restore().ok)
        XCTAssertEqual(try Data(contentsOf: file), bytes)
        XCTAssertTrue(sys.sets.isEmpty)
    }

    func testPartialRestoreRetainsOnlyOutstandingServicesAndRetries() throws {
        let sys = fake()
        sys.dns["Wi-Fi"] = ["192.168.1.1"]
        XCTAssertTrue(dns(sys).sync().ok)
        sys.failSet = ["Wi-Fi"]
        XCTAssertFalse(dns(sys).restore().ok)
        XCTAssertEqual(try backup(), ["Wi-Fi": ["192.168.1.1"]])
        XCTAssertEqual(sys.dns["iPhone USB"], [])
        sys.failSet = []
        XCTAssertTrue(dns(sys).restore().ok)
        XCTAssertEqual(sys.dns["Wi-Fi"], ["192.168.1.1"])
    }

    func testRestoreRespectsOwnerChangesAndKeepsUnavailableEntry() throws {
        let sys = fake()
        XCTAssertTrue(dns(sys).sync().ok)
        sys.dns["Wi-Fi"] = ["9.9.9.9"]
        sys.failRead = ["iPhone USB"]
        XCTAssertFalse(dns(sys).restore().ok)
        XCTAssertEqual(sys.dns["Wi-Fi"], ["9.9.9.9"])
        XCTAssertEqual(try backup(), ["iPhone USB": []])
    }

    func testSetFailureAndFalseSuccessAreReported() throws {
        let sys = fake()
        sys.failSet = ["Wi-Fi"]
        XCTAssertFalse(dns(sys).sync().ok)
        sys.failSet = []
        sys.ignoreSet = ["Wi-Fi"]
        XCTAssertFalse(dns(sys).sync().ok)
        sys.ignoreSet = ["iPhone USB"]
        XCTAssertFalse(dns(sys).restore().ok)
        XCTAssertEqual(try backup(), ["iPhone USB": []])
    }

    func testSyncReportsFailedBackupWrite() {
        let sys = fake()
        sys.dns = ["Wi-Fi": ["192.168.1.1"]]
        let blocked = SystemDNS(runner: sys, managedServer: "1.1.1.1", backupPath: tmp.appendingPathComponent(String(repeating: "a", count: 252)).path).sync()
        XCTAssertTrue(sys.sets.isEmpty)
        XCTAssertFalse(blocked.ok)
        XCTAssertTrue(blocked.message.hasPrefix("Failed saving DNS backup"))
    }

    func testRestorePutsOriginalsBackClearsOursAndDeletesBackup() throws {
        let sys = fake()
        sys.dns = ["Wi-Fi": ["192.168.1.1"], "iPhone USB": [], "Thunderbolt Ethernet": ["1.1.1.1"], "Bluetooth PAN": ["9.9.9.9"]]
        _ = dns(sys).sync()
        sys.failSet = []
        let outcome = dns(sys).restore()
        XCTAssertTrue(outcome.ok)
        XCTAssertEqual(sys.dns["Wi-Fi"], ["192.168.1.1"])
        XCTAssertEqual(sys.dns["iPhone USB"], [])
        XCTAssertEqual(sys.dns["Thunderbolt Ethernet"], [], "no backup + our resolver → DHCP")
        XCTAssertEqual(sys.dns["Bluetooth PAN"], ["9.9.9.9"], "a user's own setting is never touched")
        XCTAssertFalse(FileManager.default.fileExists(atPath: tmp.appendingPathComponent("dns_backup.json").path))
        XCTAssertEqual(Set(outcome.changedServices), ["Wi-Fi", "iPhone USB", "Thunderbolt Ethernet"])
        XCTAssertEqual(dns(sys).restore().message, "Restored DNS on: none needed")
    }

    // MARK: PF egress

    func testRuleFormatValidatesAndDeduplicates() throws {
        XCTAssertEqual(
            try PFEgress.rule(ips: ["203.0.113.5", " 203.0.113.6", "203.0.113.5", ""], port: "8443"),
            "pass out quick proto { tcp, udp } from any to { 203.0.113.5, 203.0.113.6 } port 8443 group 889 keep state (if-bound)\n"
        )
        XCTAssertNoThrow(try PFEgress.rule(ips: ["2001:db8::1"], port: "443"))
        XCTAssertThrowsError(try PFEgress.rule(ips: [], port: "443")) { XCTAssertEqual($0 as? PFEgress.RuleError, .noAddresses) }
        XCTAssertThrowsError(try PFEgress.rule(ips: ["example.com"], port: "443"))
        XCTAssertThrowsError(try PFEgress.rule(ips: ["203.0.113.5/24"], port: "443"))
        XCTAssertThrowsError(try PFEgress.rule(ips: ["203.0.113.5; pass all"], port: "443"))
        for bad in ["0", "65536", "x", "443 group 0"] {
            XCTAssertThrowsError(try PFEgress.rule(ips: ["203.0.113.5"], port: bad), bad)
        }
    }

    func testRuleIsValidPFSyntax() throws {
        let file = tmp.appendingPathComponent("egress.conf")
        try PFEgress.rule(ips: ["203.0.113.5", "198.51.100.7"], port: "443").write(to: file, atomically: true, encoding: .utf8)
        let res = ProcessCommandRunner().run(PFEgress.pfctl, ["-n", "-f", file.path], timeout: 10)
        XCTAssertTrue(res.succeeded, res.stderr)
    }

    func testApplyWritesFileThenLoadsAnchor() throws {
        let sys = fake()
        let file = tmp.appendingPathComponent("pf.egress.conf").path
        let written = PFEgress.apply(ips: ["203.0.113.5"], port: "443", file: file, load: false, runner: sys)
        XCTAssertTrue(written.ok)
        XCTAssertTrue(sys.calls.isEmpty, "write-only never touches pfctl")
        XCTAssertTrue(try String(contentsOfFile: file, encoding: .utf8).contains("203.0.113.5"))
        let loaded = PFEgress.apply(ips: ["203.0.113.6"], port: "443", file: file, load: true, runner: sys)
        XCTAssertEqual(loaded.message, "Loaded nukero/egress")
        XCTAssertEqual(sys.calls.last, [PFEgress.pfctl, "-a", "nukero/egress", "-f", file])
        sys.pfctlResult = CommandOutput(status: 1, stdout: "", stderr: "pfctl: syntax error\n")
        XCTAssertEqual(PFEgress.apply(ips: ["203.0.113.6"], port: "443", file: file, load: true, runner: sys).message, "pfctl: syntax error")
        let bad = PFEgress.apply(ips: ["nope"], port: "443", file: file, load: true, runner: sys)
        XCTAssertFalse(bad.ok)
        XCTAssertTrue(try String(contentsOfFile: file, encoding: .utf8).contains("203.0.113.6"), "an invalid rule never replaces the file")
    }

    // MARK: CLI

    func testCLIContract() throws {
        let sys = fake()
        sys.dns = ["Wi-Fi": ["192.168.1.1"]]
        let backupPath = tmp.appendingPathComponent("dns_backup.json").path
        let sync = SysNetCLI.main(["dns", "sync", "--managed", "1.1.1.1", "--backup", backupPath], runner: sys)
        XCTAssertEqual(sync.code, 0)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: Data(sync.output.utf8)) as? [String: Any])
        XCTAssertEqual(object["ok"] as? Bool, true)
        XCTAssertEqual(object["message"] as? String, "Synced DNS (1.1.1.1) on: Wi-Fi, iPhone USB")

        let file = tmp.appendingPathComponent("e.conf").path
        XCTAssertEqual(SysNetCLI.main(["pf-egress", "write", "--port", "443", "--file", file, "--ip", "203.0.113.5", "--ip", "203.0.113.6", "--load"], runner: sys).code, 0)
        XCTAssertEqual(SysNetCLI.main(["pf-egress", "write", "--port", "443", "--file", file, "--ip", "bad"], runner: sys).code, 1)

        for bad in [["dns"], ["dns", "sync"], ["dns", "sync", "--managed", "x", "--backup", backupPath],
                    ["dns", "sync", "--managed", "1.1.1.1", "--backup", "relative.json"],
                    ["pf-egress", "write", "--port"], ["pf-egress", "write", "stray"], ["rm", "-rf"]] {
            XCTAssertEqual(SysNetCLI.main(bad, runner: sys).code, 2, "\(bad)")
        }
    }
}

final class KillSwitchHealthTests: XCTestCase {
    private let anchorRules = "block return out quick on lo0 proto tcp from any to 127.0.0.1 port = 10808 group 888\nblock return out quick all\n"
    private let mainRules = "scrub-anchor \"com.apple/*\" all fragment reassemble\nanchor \"nukero\" all\nanchor \"com.apple/*\" all\n"

    func testArmedNeedsEnabledLinkedAndLoaded() {
        XCTAssertEqual(PFControl.parseKillSwitchHealth(info: "Status: Enabled for 0 days", mainRules: mainRules, anchorRules: anchorRules), .armed)
    }

    func testEachMissingPieceIsNamed() {
        XCTAssertEqual(PFControl.parseKillSwitchHealth(info: "Status: Disabled", mainRules: mainRules, anchorRules: anchorRules),
                       .disarmed([.pfDisabled]))
        XCTAssertEqual(PFControl.parseKillSwitchHealth(info: "Status: Enabled", mainRules: "anchor \"com.apple/*\" all\n", anchorRules: anchorRules),
                       .disarmed([.anchorNotLinked]))
        XCTAssertEqual(PFControl.parseKillSwitchHealth(info: "Status: Enabled", mainRules: mainRules, anchorRules: ""),
                       .disarmed([.anchorRulesMissing]))
    }

    func testOtherAnchorNamesDoNotCountAsLinked() {
        let main = "anchor \"nukero-captive\" all\nanchor \"nukero/egress\" all\n"
        XCTAssertEqual(PFControl.parseKillSwitchHealth(info: "Status: Enabled", mainRules: main, anchorRules: anchorRules),
                       .disarmed([.anchorNotLinked]))
    }

    func testFailedPfctlIsUnknownNotDisarmed() {
        // `-s info` answers "Disabled" but the ruleset read times out: still unknown, never a re-arm trigger.
        let runner = ScriptedPfctl { args in
            args.contains("rules") || args == ["-sr"] ? CommandOutput(status: 124, stdout: "", timedOut: true)
                                   : CommandOutput(status: 0, stdout: "Status: Disabled\n")
        }
        XCTAssertFalse(PFControl.getStatus(runner: runner).readable)
        XCTAssertEqual(PFControl.killSwitchHealth(runner: runner),
                       .unknown("pfctl -sr timed out, pfctl -a nukero -s rules timed out"))
    }
}

/// Answers every `pfctl` call (also through `sudo -n` when tests run unprivileged) from a closure.
private struct ScriptedPfctl: CommandRunner {
    let answer: @Sendable ([String]) -> CommandOutput

    func run(_ path: String, _ args: [String], timeout: TimeInterval) -> CommandOutput {
        let pfArgs = (path as NSString).lastPathComponent == "sudo" ? Array(args.dropFirst(2)) : args
        return answer(pfArgs)
    }
}
