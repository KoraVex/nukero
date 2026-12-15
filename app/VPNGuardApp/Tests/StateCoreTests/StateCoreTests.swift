import CoreRuntime
import Foundation
import StateCore
import SysNetCore
import VPNGuardSchema
import XCTest

/// Answers each exit-IP mirror after a delay, to exercise the parallel walk.
private struct SlowMirrorRunner: CommandRunner {
    let delays: [String: TimeInterval]

    func run(_ path: String, _ args: [String], timeout: TimeInterval) -> CommandOutput {
        let url = args.last ?? ""
        let host = delays.keys.first(where: { url.contains($0) }) ?? ""
        Thread.sleep(forTimeInterval: delays[host] ?? 0)
        switch host {
        case "ipinfo.io":
            return CommandOutput(status: 0, stdout: #"{"ip":"198.51.100.1","country":"DE","city":"Frankfurt am Main","org":"AS64500 Example"}"#)
        case "api.ip.sb":
            return CommandOutput(status: 0, stdout: #"{"ip":"198.51.100.2","country_code":"DE","city":"","organization":"Example"}"#)
        default:
            return CommandOutput(status: 0, stdout: #"{"ip":"198.51.100.3","country_iso":"DE","city":"","asn_org":"Example"}"#)
        }
    }
}

private struct FakeRunner: CommandRunner {
    let table: [String: CommandOutput]

    func run(_ path: String, _ args: [String], timeout: TimeInterval) -> CommandOutput {
        let full = ([path] + args).joined(separator: " ")
        if let out = table[full] { return out }
        let base = (path as NSString).lastPathComponent
        let short = ([base] + args).joined(separator: " ")
        if let out = table[short] { return out }
        return CommandOutput(status: 1, stdout: "", stderr: "not stubbed: \(short)")
    }
}

private struct FakeProber: BypassProbing {
    let resolved: [String: [String]]
    let iface: String?

    func resolveHostIPv4(_ host: String) -> [String] {
        resolved[host] ?? FallbackBypassProber().resolveHostIPv4(host)
    }

    func physicalDefaultInterface() -> String? {
        iface
    }
}

final class StateCoreTests: XCTestCase {
    private func makeTempDir() throws -> URL {
        let dir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vpnguard-statecore-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: dir) }
        return dir
    }

    func testPauseStateStoreLifecycle() throws {
        let dir = try makeTempDir()
        let paths = VPNGuardPaths.under(root: dir.path)
        XCTAssertFalse(PauseStateStore.isCaptivePauseActive(paths: paths))
        try AtomicFile.writeText("1900000000\n", to: paths.pauseUntilFile, mode: 0o644)
        try AtomicFile.writeText("tok-1\n", to: paths.pauseTokenFile, mode: 0o644)

        XCTAssertTrue(PauseStateStore.isCaptivePauseActive(paths: paths))
        XCTAssertEqual(PauseStateStore.readPauseUntil(paths: paths), 1_900_000_000)
        XCTAssertEqual(PauseStateStore.readPauseToken(paths: paths), "tok-1")

        PauseStateStore.clearPauseState(paths: paths, killWatcher: false)
        XCTAssertFalse(PauseStateStore.isCaptivePauseActive(paths: paths))
        XCTAssertNil(PauseStateStore.readPauseToken(paths: paths))
    }

    func testDaemonStatusReaderParsesLaunchctlPsAndUtun() {
        let runner = FakeRunner(table: [
            "launchctl print system/com.vpnguard.xray": CommandOutput(
                status: 0,
                stdout: "system/com.vpnguard.xray = {\n    state = running\n    pid = 1234\n}\n"
            ),
            "ps -o user,group,uid,gid -p 1234": CommandOutput(
                status: 0,
                stdout: "USER GROUP UID GID\n_vpnguard_proxy vpnguard-proxy 489 889\n"
            ),
            "ifconfig utun99": CommandOutput(
                status: 0,
                stdout: "utun99: flags=8051<UP,POINTOPOINT,RUNNING,MULTICAST> mtu 1500\n\tinet 172.19.0.1 --> 172.19.0.2 netmask 0xfffffffc\n"
            ),
        ])

        let xray = DaemonStatusReader.getXrayProcessStatus(runner: runner)
        XCTAssertTrue(xray.running)
        XCTAssertEqual(xray.pid, 1234)
        XCTAssertEqual(xray.user, "_vpnguard_proxy")
        XCTAssertEqual(xray.group, "vpnguard-proxy")
        XCTAssertEqual(xray.gid, 889)
        XCTAssertFalse(xray.isRoot)

        let utun = DaemonStatusReader.getUtunStatus(runner: runner)
        XCTAssertTrue(utun.active)
        XCTAssertEqual(utun.interface, "utun99")
        XCTAssertEqual(utun.ip, "172.19.0.1")
    }

    func testUpstreamEngineRegistryAndAwgStatus() throws {
        let dir = try makeTempDir()
        let paths = VPNGuardPaths.under(root: dir.path)
        XCTAssertEqual(UpstreamEngineRegistry.activeEngine(paths: paths), .xray)

        try AtomicFile.writeText(#"{"engine":"awg"}"#, to: paths.activeServerMetaPath, mode: 0o644)
        XCTAssertEqual(UpstreamEngineRegistry.activeEngine(paths: paths), .amneziaWG)

        try AtomicFile.writeText(#"{"pid":777,"up":true,"lastHandshakeUnix":1000}"#, to: paths.awgStatusPath, mode: 0o644)
        let proc = EngineProcessSnapshot(engine: "awg", running: true, pid: 777, user: "_vpnguard_proxy", group: "vpnguard-proxy", isRoot: false, gid: 889)
        let st = UpstreamEngineRegistry.upstreamStatus(engine: .amneziaWG, proc: proc, paths: paths, now: 1045)
        XCTAssertEqual(st.engine, "awg")
        XCTAssertEqual(st.lastHandshakeAgeSec, 45)
    }

    func testRelayEndpointResolverTwoHopAndMetadataSync() throws {
        let dir = try makeTempDir()
        let paths = VPNGuardPaths.under(root: dir.path)
        let storeJSON = """
        {
          "activeId": "exit-1",
          "preferredId": "exit-1",
          "servers": [
            {"id": "entry-1", "name": "Entry", "protocol": "vless", "host": "entry.example.com", "port": 8443, "resolvedIps": ["203.0.113.10"]},
            {"id": "exit-1", "name": "Exit", "protocol": "vless", "host": "exit.example.com", "port": 443, "resolvedIps": ["203.0.113.20"], "relayServerId": "entry-1"}
          ]
        }
        """
        try AtomicFile.writeText(storeJSON, to: paths.serversFilePath, mode: 0o600)

        let prober = FakeProber(resolved: [:], iface: "en0")
        let (ips, port) = RelayEndpointResolver.getActiveRelayEndpoint(paths: paths, prober: prober)
        XCTAssertEqual(ips, ["203.0.113.10"])
        XCTAssertEqual(port, 8443)

        RelayEndpointResolver.syncActiveServerMetadata(paths: paths)
        let meta = try JSONValue.parse(data: Data(contentsOf: URL(fileURLWithPath: paths.activeServerMetaPath)))
        XCTAssertEqual(meta["relayIp"], .string("203.0.113.10"))
        XCTAssertEqual(meta["relayPort"], .int(8443))
        XCTAssertEqual(meta["relayServerId"], .string("entry-1"))
        XCTAssertEqual(meta["relayServerName"], .string("Entry"))
        XCTAssertEqual(meta["serverCount"], .int(2))
    }

    func testIPProbesParsesMirrorFallbacks() {
        let runner = FakeRunner(table: [
            "curl -s --max-time 2.5 -x socks5h://127.0.0.1:18088 https://ipinfo.io/json": CommandOutput(status: 7, stdout: ""),
            "curl -s --max-time 2.5 -x socks5h://127.0.0.1:18088 https://api.ip.sb/geoip": CommandOutput(
                status: 0,
                stdout: #"{"ip":"198.51.100.7","country_code":"NL","city":"Amsterdam","organization":"ExampleNet"}"#
            ),
        ])
        let res = IPProbes.querySocks5IP(host: "127.0.0.1", port: 18088, timeout: 2.5, runner: runner)
        XCTAssertEqual(res?["ip"], .string("198.51.100.7"))
        XCTAssertEqual(res?["country"], .string("NL"))
        XCTAssertEqual(res?["org"], .string("ExampleNet"))
    }

    /// Mirrors run in parallel, yet a fast lower-priority answer never beats a slower ipinfo one.
    func testIPProbesQueryMirrorsInParallelAndKeepPriority() {
        let runner = SlowMirrorRunner(delays: ["ipinfo.io": 0.6, "api.ip.sb": 0.05, "ifconfig.co": 0.05])
        let started = Date()
        let res = IPProbes.querySocks5IP(host: "127.0.0.1", port: 18088, timeout: 4, runner: runner)
        let elapsed = Date().timeIntervalSince(started)
        XCTAssertEqual(res?["ip"], .string("198.51.100.1"), "ipinfo has priority")
        XCTAssertEqual(res?["city"], .string("Frankfurt am Main"))
        XCTAssertLessThan(elapsed, 1.2, "mirrors ran at once, not one after another")
    }

    func testNetworkConflictsDetectsTunnelsIPv6ProxiesAndDNS() {
        let runner = FakeRunner(table: [
            "netstat -rn -f inet": CommandOutput(
                status: 0,
                stdout: "Destination Gateway Flags Netif\n0.0.0.0/1 link#12 UCS utun3\ndefault link#99 UCS utun99\ndefault 10.0.0.1 UGScI utun7\n"
            ),
            "netstat -rn -f inet6": CommandOutput(
                status: 0,
                stdout: "Destination Gateway Flags Netif\ndefault fe80::1%en0 UGc en0\n"
            ),
            "scutil --proxy": CommandOutput(
                status: 0,
                stdout: "HTTPEnable : 1\nHTTPProxy : 127.0.0.1\nHTTPPort : 8080\nSOCKSEnable : 1\nSOCKSProxy : 127.0.0.1\nSOCKSPort : 18088\n"
            ),
            "scutil --dns": CommandOutput(
                status: 0,
                stdout: "nameserver[0] : 198.18.0.2\nnameserver[1] : 127.0.0.1\n"
            ),
        ])

        XCTAssertEqual(NetworkConflicts.detectConflictingVPNTunnels(runner: runner), ["utun3"])
        XCTAssertEqual(NetworkConflicts.detectIPv6OnlyNetwork(runner: runner), [NetworkConflicts.ipv6OnlyNetworkWarning])
        XCTAssertEqual(NetworkConflicts.detectForeignSystemProxies(runner: runner), ["HTTP 127.0.0.1:8080"])
        let (dnsC, dnsW) = NetworkConflicts.detectForeignDNSResolvers(runner: runner)
        XCTAssertEqual(dnsC, ["198.18.0.2"])
        XCTAssertEqual(dnsW, ["127.0.0.1"])
    }

    func testPFControlParsesBlockedPacketsAndInterfaces() {
        let rulesOut = """
        pass out quick on lo0 all
          [ Evaluations: 10 Packets: 5 Bytes: 100 States: 0 ]
        block return out quick all
          [ Evaluations: 20 Packets: 17 Bytes: 200 States: 0 ]
        """
        XCTAssertEqual(PFControl.parseBlockedPackets(rulesOut.components(separatedBy: .newlines)), 17)

        let ifc = """
        lo0: flags=8049
        \tinet 127.0.0.1 netmask 0xff000000
        en0: flags=8863
        \tinet 192.168.1.50 netmask 0xffffff00
        \tinet6 fe80::1%en0 prefixlen 64
        \tinet6 2001:db8::50 prefixlen 64
        utun99: flags=8051
        \tinet 172.19.0.1 --> 172.19.0.2
        """
        let (v4, v6) = PFControl.extractNonTunnelInterfaceIPs(ifc)
        XCTAssertEqual(v4, ["192.168.1.50"])
        XCTAssertEqual(v6, ["2001:db8::50"])
    }
}
