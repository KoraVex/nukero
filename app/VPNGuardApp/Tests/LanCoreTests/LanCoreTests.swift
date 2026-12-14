import BypassProbeCore
import CoreRuntime
import Foundation
import LanCore
import SysNetCore
import VPNGuardSchema
import XCTest

private final class MockLanCommandRunner: CommandRunner, @unchecked Sendable {
    var calls: [[String]] = []
    var handler: (String, [String]) -> CommandOutput

    init(handler: @escaping (String, [String]) -> CommandOutput) {
        self.handler = handler
    }

    func run(_ path: String, _ args: [String], timeout: TimeInterval) -> CommandOutput {
        calls.append([path] + args)
        return handler(path, args)
    }
}

final class LanCoreTests: XCTestCase {
    private var tmpDir: URL!
    private var paths: VPNGuardPaths!

    override func setUpWithError() throws {
        tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vpnguard-lan-tests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        paths = VPNGuardPaths.under(root: tmpDir.path)
    }

    override func tearDownWithError() throws {
        try? FileManager.default.removeItem(at: tmpDir)
    }

    func testValidateRFC1918HostIP() throws {
        for ip in ["10.0.0.1", "172.16.0.1", "172.31.255.254", "192.168.1.1"] {
            XCTAssertEqual(try LanAllowStore.validateRFC1918HostIP(ip), ip)
        }
        let invalid = [
            "8.8.8.8", "1.1.1.1", "127.0.0.1", "169.254.1.1",
            "172.15.0.1", "172.32.0.1", "224.0.0.251",
            "192.168.1.0/24", "google.com", "::1", "",
        ]
        for bad in invalid {
            XCTAssertThrowsError(try LanAllowStore.validateRFC1918HostIP(bad), "Should reject \(bad)")
        }
    }

    func testValidateLanAllowPayloadStrictSchema() throws {
        XCTAssertThrowsError(try LanAllowStore.validatePayload(.object(["enabled": .int(1), "hosts": .array([])])))
        XCTAssertThrowsError(try LanAllowStore.validatePayload(.object([
            "enabled": .bool(true),
            "hosts": .array([.object(["ip": .string("192.168.1.1"), "label": .string("bad\nline")])]),
        ])))
        XCTAssertThrowsError(try LanAllowStore.validatePayload(.object([
            "enabled": .bool(true),
            "hosts": .array([.object(["ip": .string("192.168.1.1"), "label": .string(String(repeating: "x", count: 65))])]),
        ])))
        XCTAssertThrowsError(try LanAllowStore.validatePayload(.object([
            "enabled": .bool(true),
            "hosts": .array([
                .object(["ip": .string("192.168.1.1")]),
                .object(["ip": .string("192.168.1.1")]),
            ]),
        ])))

        let ok = try LanAllowStore.validatePayload(.object([
            "enabled": .bool(true),
            "hosts": .array([.object(["ip": .string(" 192.168.1.1 "), "label": .string("  Router  ")])]),
        ]))
        XCTAssertEqual(ok, LanAllowApplyPayload(enabled: true, hosts: [LanHostEntry(ip: "192.168.1.1", label: "Router")]))
    }

    func testWriteFilesEmptyTxtWhenDisabledOrEmpty() throws {
        try LanAllowStore.writeFiles(
            LanAllowApplyPayload(enabled: true, hosts: [LanHostEntry(ip: "192.168.1.1", label: "Router")]),
            paths: paths
        )
        XCTAssertEqual(try String(contentsOfFile: paths.lanAllowTxtPath, encoding: .utf8), "192.168.1.1\n")

        try LanAllowStore.writeFiles(LanAllowApplyPayload(enabled: true, hosts: []), paths: paths)
        XCTAssertEqual(try String(contentsOfFile: paths.lanAllowTxtPath, encoding: .utf8), "")

        try LanAllowStore.writeFiles(
            LanAllowApplyPayload(enabled: false, hosts: [LanHostEntry(ip: "192.168.1.1", label: "Router")]),
            paths: paths
        )
        XCTAssertEqual(try String(contentsOfFile: paths.lanAllowTxtPath, encoding: .utf8), "")
    }

    func testApplyRollbackOnPFFailure() throws {
        try LanAllowStore.writeFiles(LanAllowApplyPayload(enabled: false, hosts: []), paths: paths)

        let runner = MockLanCommandRunner { _, args in
            if args.contains("vpnguard") && args.contains("rules") && args.contains("-v") {
                return CommandOutput(status: 0, stdout: "block return out quick all\n")
            }
            if args.contains("replace") {
                return CommandOutput(status: 1, stdout: "", stderr: "pfctl boom")
            }
            return CommandOutput(status: 0, stdout: "")
        }

        XCTAssertThrowsError(try LanAllowStore.applyLocked(
            LanAllowApplyPayload(enabled: true, hosts: [LanHostEntry(ip: "192.168.1.50", label: "TV")]),
            paths: paths,
            runner: runner
        ))
        XCTAssertEqual(try String(contentsOfFile: paths.lanAllowTxtPath, encoding: .utf8), "")
        XCTAssertFalse(LanAllowStore.readConfig(paths: paths).enabled)
    }

    func testSyncPFKillsStatesOnlyForRemovedIPs() throws {
        try AtomicFile.writeText("192.168.1.1\n", to: paths.lanAllowTxtPath, mode: 0o644)

        let runner = MockLanCommandRunner { _, args in
            if args.contains("-T") && args.contains("show") {
                return CommandOutput(status: 0, stdout: "192.168.1.1\n192.168.1.50\n")
            }
            return CommandOutput(status: 0, stdout: "")
        }

        let (ok, _) = LanAllowStore.syncPfLanTable(paths: paths, killRemoved: true, runner: runner)
        XCTAssertTrue(ok)
        XCTAssertTrue(runner.calls.contains([PFControl.pfctl, "-k", "0.0.0.0/0", "-k", "192.168.1.50"]))
        XCTAssertFalse(runner.calls.contains([PFControl.pfctl, "-k", "0.0.0.0/0", "-k", "192.168.1.1"]))
    }

    func testMacNormalizationVendorAndArpParsing() {
        XCTAssertEqual(LanDiscovery.normalizeMacAddress("6:42:5:1:9e:f6"), "06:42:05:01:9e:f6")
        XCTAssertNil(LanDiscovery.normalizeMacAddress("(incomplete)"))
        XCTAssertNil(LanDiscovery.normalizeMacAddress("ff:ff:ff:ff:ff:ff"))
        XCTAssertNil(LanDiscovery.normalizeMacAddress("00:00:00:00:00:00"))

        XCTAssertEqual(LanDiscovery.lookupMacVendor("50:ff:20:11:22:33"), "Keenetic")
        XCTAssertEqual(LanDiscovery.lookupMacVendor("06:42:05:01:9e:f6"), "Private MAC")
        XCTAssertNil(LanDiscovery.lookupMacVendor("00:01:02:03:04:05"))

        let arpSample = """
        ? (192.168.1.1) at 50:ff:20:aa:bb:cc on en0 ifscope [ethernet]
        ? (192.168.1.10) at 6:42:5:1:9e:f6 on en0 ifscope [ethernet]
        ? (192.168.1.20) at (incomplete) on en0 ifscope [ethernet]
        ? (8.8.8.8) at 00:11:22:33:44:55 on en0 ifscope [ethernet]
        ? (192.168.1.42) at aa:bb:cc:dd:ee:ff on en0 ifscope [ethernet]
        """
        let parsed = LanDiscovery.parseArpTableOutput(arpSample, localIP: "192.168.1.42")
        XCTAssertEqual(parsed, [
            "192.168.1.1": "50:ff:20:aa:bb:cc",
            "192.168.1.10": "06:42:05:01:9e:f6",
        ])
    }

    func testCappedSubnetAndSuggestedLabels() throws {
        let (subnet16, hosts16) = try LanDiscovery.computeCappedIPv4ScanSubnet(localIP: "10.0.5.42", netmask: "255.255.0.0")
        XCTAssertEqual(subnet16, "10.0.5.0/24")
        XCTAssertEqual(hosts16.count, 253)
        XCTAssertFalse(hosts16.contains("10.0.5.42"))

        let (subnet29, hosts29) = try LanDiscovery.computeCappedIPv4ScanSubnet(localIP: "192.168.1.10", netmask: "255.255.255.248")
        XCTAssertEqual(subnet29, "192.168.1.8/29")
        XCTAssertEqual(hosts29.count, 5)

        XCTAssertEqual(LanDiscovery.buildSuggestedDeviceLabel(isGateway: true, hostname: nil, vendor: "Keenetic", services: []), "Роутер (Keenetic)")
        XCTAssertEqual(LanDiscovery.buildSuggestedDeviceLabel(isGateway: true, hostname: nil, vendor: "Private MAC", services: []), "Роутер")
        XCTAssertEqual(LanDiscovery.buildSuggestedDeviceLabel(isGateway: false, hostname: "Shield", vendor: nil, services: ["ADB"]), "Shield (ADB)")
        XCTAssertEqual(LanDiscovery.buildSuggestedDeviceLabel(isGateway: false, hostname: "LivingRoomTV", vendor: nil, services: ["ADB"]), "LivingRoomTV")
        XCTAssertEqual(LanDiscovery.buildSuggestedDeviceLabel(isGateway: false, hostname: nil, vendor: "Private MAC", services: []), "Устройство (Private MAC)")
    }

    func testMDNSCodecAndRFC1918Filtering() {
        let query = MDNSCodec.buildQUQuery(qnames: ["_http._tcp.local"], qtype: 12)
        XCTAssertGreaterThan(query.count, 12)
        // QDCOUNT = 1, QCLASS = 0x8001 (QU bit set)
        XCTAssertEqual(query[5], 1)
        XCTAssertEqual(query[query.count - 2], 0x80)
        XCTAssertEqual(query[query.count - 1], 0x01)

        // Build synthetic mDNS response with two A records: one RFC1918 (192.168.1.77), one public (8.8.8.8)
        var pkt = Data([
            0x00, 0x00, 0x84, 0x00, // flags = response
            0x00, 0x00, 0x00, 0x02, // 0 questions, 2 answers
            0x00, 0x00, 0x00, 0x00,
        ])
        // Answer 1: "appletv.local." A 192.168.1.77
        pkt.append(7)
        pkt.append(contentsOf: "appletv".utf8)
        pkt.append(5)
        pkt.append(contentsOf: "local".utf8)
        pkt.append(0)
        pkt.append(contentsOf: [0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x78, 0x00, 0x04, 192, 168, 1, 77])
        // Answer 2: "public.local." A 8.8.8.8
        pkt.append(6)
        pkt.append(contentsOf: "public".utf8)
        pkt.append(5)
        pkt.append(contentsOf: "local".utf8)
        pkt.append(0)
        pkt.append(contentsOf: [0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x78, 0x00, 0x04, 8, 8, 8, 8])

        // MDNSCodec returns both (policy-free)
        let rawParsed = MDNSCodec.parseResponse(packet: pkt)
        XCTAssertEqual(rawParsed.aRecords.count, 2)

        // LanDiscovery filters out non-RFC1918
        let filtered = LanDiscovery.parseMDNSResponseNames(packet: pkt)
        XCTAssertEqual(filtered, ["192.168.1.77": "appletv"])
    }
}
