import BypassProbeCore
import CoreRuntime
import Darwin
import Foundation
import VPNGuardSchema
import XCTest

private struct StubCommandRunner: CommandRunner {
    let handler: @Sendable (String, [String], Data?, TimeInterval) -> CommandOutput

    func run(_ path: String, _ args: [String], timeout: TimeInterval) -> CommandOutput {
        handler(path, args, nil, timeout)
    }

    func run(_ path: String, _ args: [String], stdin: Data?, timeout: TimeInterval) -> CommandOutput {
        handler(path, args, stdin, timeout)
    }
}

private final class CaptureBox: @unchecked Sendable {
    private let lock = NSLock()
    private var _args: [String] = []
    private var _stdin: String = ""

    func set(args: [String], stdin: String) {
        lock.lock()
        _args = args
        _stdin = stdin
        lock.unlock()
    }

    var args: [String] {
        lock.lock()
        defer { lock.unlock() }
        return _args
    }

    var stdin: String {
        lock.lock()
        defer { lock.unlock() }
        return _stdin
    }
}

final class BypassProbeCoreTests: XCTestCase {
    private var repoRoot: URL {
        URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent() // BypassProbeCoreTests
            .deletingLastPathComponent() // Tests
            .deletingLastPathComponent() // app/VPNGuardApp
            .deletingLastPathComponent() // app
            .deletingLastPathComponent() // repo root
    }

    // MARK: - IDNA & Punycode (RFC 3492 + UTS #46)

    func testIDNAVectors() throws {
        let cases: [(String, [String])] = [
            ("relay.example.com", ["relay", "example", "com"]),
            ("relay.example.com.", ["relay", "example", "com"]),
            ("bücher.example.com", ["xn--bcher-kva", "example", "com"]),
            ("президент.рф", ["xn--d1abbgf6aiiy", "xn--p1ai"]),
            ("例え.jp", ["xn--r8jz45g", "jp"]),
            ("münchen。de", ["xn--mnchen-3ya", "de"]),
            ("UPPER.example.COM", ["UPPER", "example", "COM"]),
        ]
        for (host, expected) in cases {
            let labels = try IDNA.encodeLabels(host).map { String(decoding: $0, as: UTF8.self) }
            XCTAssertEqual(labels, expected, "IDNA mismatch for \(host)")
        }

        XCTAssertThrowsError(try IDNA.encodeLabels(""))
        XCTAssertThrowsError(try IDNA.encodeLabels("   "))
        XCTAssertThrowsError(try IDNA.encodeLabels("a..b"))
        XCTAssertThrowsError(try IDNA.encodeLabels(String(repeating: "a", count: 64) + ".com"))
    }

    // MARK: - RFC 1035 DNS Codec & Compression Bomb Safety

    func testDNSAQueryBuildAndParseCompressedResponse() throws {
        let txId: UInt16 = 0x1234
        let query = try DNSCodec.buildAQuery(hostname: "relay.example.com", txId: txId)
        XCTAssertGreaterThan(query.count, 12)

        // Synthetic DNS response with pointer compression (0xC0 0x0C) back to QNAME
        var resp = Data()
        resp.append(contentsOf: [0x12, 0x34, 0x81, 0x80, 0x00, 0x01, 0x00, 0x02, 0x00, 0x00, 0x00, 0x00])
        resp.append(query.subdata(in: 12..<query.count))
        // Answer 1: A 203.0.113.77
        resp.append(contentsOf: [0xC0, 0x0C, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x3C, 0x00, 0x04, 203, 0, 113, 77])
        // Answer 2: duplicate A 203.0.113.77 (must be deduplicated)
        resp.append(contentsOf: [0xC0, 0x0C, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x3C, 0x00, 0x04, 203, 0, 113, 77])

        XCTAssertEqual(DNSCodec.parseAResponse(packet: resp, expectedTxId: txId), ["203.0.113.77"])
        XCTAssertEqual(DNSCodec.parseAResponse(packet: resp, expectedTxId: txId + 1), [])
    }

    func testDNSRejectsCompressionBombAndTruncatedPointers() {
        // Truncated pointer at end of packet
        let truncated = Data([0xC0])
        XCTAssertThrowsError(try DNSCodec.skipDNSName(packet: truncated, offset: 0))

        // Chain of 40 single-byte labels exceeds 32-hop limit
        var tooManyLabels = Data()
        for _ in 0..<40 {
            tooManyLabels.append(1)
            tooManyLabels.append(0x61)
        }
        tooManyLabels.append(0)
        XCTAssertThrowsError(try DNSCodec.skipDNSName(packet: tooManyLabels, offset: 0))

        // Invalid top bits (0x40 / 0x80)
        let badBits = Data([0x80, 0x00])
        XCTAssertThrowsError(try DNSCodec.skipDNSName(packet: badBits, offset: 0))

        // NXDOMAIN (RCODE=3) returns empty
        let nxdomain = Data([0x12, 0x34, 0x81, 0x83, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00])
        XCTAssertEqual(DNSCodec.parseAResponse(packet: nxdomain, expectedTxId: 0x1234), [])
    }

    // MARK: - Physical Interface & IPv6-only Fail-Closed

    func testPhysicalInterfaceParsingIgnoresUtunAndHandlesIPv6Only() {
        let dualStack = """
        Routing tables
        Internet:
        Destination        Gateway            Flags               Netif Expire
        default            link#22            UCSg               utun99
        default            192.168.1.1        UGScIg                en5
        """
        XCTAssertEqual(PhysicalInterface.parsePhysicalDefaultInterface(netstatIPv4Output: dualStack), "en5")

        let ipv6Only = """
        Routing tables
        Internet:
        Destination        Gateway            Flags               Netif Expire
        0/1                172.19.0.1         UGScg               utun99
        """
        XCTAssertNil(PhysicalInterface.parsePhysicalDefaultInterface(netstatIPv4Output: ipv6Only))

        let runner = StubCommandRunner { path, args, _, _ in
            if path.hasSuffix("netstat") && args == ["-rn", "-f", "inet"] {
                return CommandOutput(status: 0, stdout: ipv6Only)
            }
            return CommandOutput(status: 1, stdout: "")
        }
        XCTAssertFalse(PhysicalInterface.hasPhysicalIPv4DefaultRoute(runner: runner))
    }

    // MARK: - Real Loopback TCP RTT & Direct UDP DNS Probe

    func testProbeTCPRttSingleAgainstLoopbackListener() throws {
        let listenSock = socket(AF_INET, SOCK_STREAM, 0)
        XCTAssertGreaterThanOrEqual(listenSock, 0)
        defer { close(listenSock) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(listenSock, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bindRes, 0)
        XCTAssertEqual(listen(listenSock, 4), 0)

        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        let gn = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(listenSock, sa, &boundLen)
            }
        }
        XCTAssertEqual(gn, 0)
        let port = Int(UInt16(bigEndian: boundAddr.sin_port))

        let (rtt, err) = ProbeWorker.probeTCPRttSingle(targetIP: "127.0.0.1", port: port, ifIndex: nil, timeout: 1.0)
        XCTAssertNil(err)
        XCTAssertNotNil(rtt)
        XCTAssertGreaterThanOrEqual(rtt ?? 0, 1)
    }

    func testDirectUDPDNSLookupAgainstLoopbackResponder() throws {
        let srvSock = socket(AF_INET, SOCK_DGRAM, 0)
        XCTAssertGreaterThanOrEqual(srvSock, 0)
        defer { close(srvSock) }

        var addr = sockaddr_in()
        addr.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        addr.sin_family = sa_family_t(AF_INET)
        addr.sin_port = 0
        inet_pton(AF_INET, "127.0.0.1", &addr.sin_addr)

        let bindRes = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                Darwin.bind(srvSock, sa, socklen_t(MemoryLayout<sockaddr_in>.size))
            }
        }
        XCTAssertEqual(bindRes, 0)

        var boundAddr = sockaddr_in()
        var boundLen = socklen_t(MemoryLayout<sockaddr_in>.size)
        _ = withUnsafeMutablePointer(to: &boundAddr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                getsockname(srvSock, sa, &boundLen)
            }
        }
        let port = UInt16(bigEndian: boundAddr.sin_port)

        let ready = DispatchSemaphore(value: 0)
        DispatchQueue.global(qos: .userInitiated).async {
            ready.signal()
            var buf = [UInt8](repeating: 0, count: 512)
            var clientAddr = sockaddr_in()
            var clientLen = socklen_t(MemoryLayout<sockaddr_in>.size)
            let n = buf.withUnsafeMutableBytes { raw -> Int in
                guard let base = raw.baseAddress else { return -1 }
                return withUnsafeMutablePointer(to: &clientAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        recvfrom(srvSock, base, raw.count, 0, sa, &clientLen)
                    }
                }
            }
            guard n >= 12 else { return }
            let tx0 = buf[0]
            let tx1 = buf[1]
            var resp = Data([tx0, tx1, 0x81, 0x80, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00])
            resp.append(contentsOf: buf[12..<n])
            resp.append(contentsOf: [0xC0, 0x0C, 0x00, 0x01, 0x00, 0x01, 0x00, 0x00, 0x00, 0x3C, 0x00, 0x04, 198, 51, 100, 42])
            resp.withUnsafeBytes { raw in
                guard let base = raw.baseAddress else { return }
                _ = withUnsafePointer(to: &clientAddr) { ptr in
                    ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sa in
                        sendto(srvSock, base, raw.count, 0, sa, clientLen)
                    }
                }
            }
        }
        ready.wait()

        let ips = ProbeWorker.directUDPDNSLookup(
            host: "relay.example.com",
            ifIndex: nil,
            dnsServers: ["127.0.0.1"],
            timeout: 1.5,
            port: port
        )
        XCTAssertEqual(ips, ["198.51.100.42"])
    }

    // MARK: - AWG Handshake Probe Mock

    func testProbeAWGHandshakeSinglePinsEndpointViaStdin() throws {
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vpnguard-awg-mock-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let fakeAwg = tmpDir.appendingPathComponent("vpnguard-awg").path
        try Data("#!/bin/sh\n".utf8).write(to: URL(fileURLWithPath: fakeAwg))

        let box = CaptureBox()
        let runner = StubCommandRunner { _, args, stdin, _ in
            box.set(args: args, stdin: stdin.flatMap { String(data: $0, encoding: .utf8) } ?? "")
            return CommandOutput(status: 0, stdout: #"{"reachable":true,"latencyMs":37}"# + "\n")
        }

        let cfg: [String: JSONValue] = [
            "interface": .object(["privateKey": .string("DUMMY_PRIV_KEY")]),
            "peer": .object(["publicKey": .string("DUMMY_PUB_KEY"), "endpoint": .string("old.example.com:51820")]),
        ]

        let (rtt, err) = ProbeWorker.probeAWGHandshakeSingle(
            targetIP: "203.0.113.7",
            port: 51820,
            iface: "en0",
            probeConfig: cfg,
            awgBin: fakeAwg,
            timeout: 3.0,
            runner: runner
        )
        XCTAssertNil(err)
        XCTAssertEqual(rtt, 37)
        XCTAssertEqual(box.args, ["probe", "--bind-interface", "en0", "--timeout", "3"])
        let parsedIn = try JSONValue.parse(string: box.stdin)
        XCTAssertEqual(parsedIn["peer"]?["endpoint"], .string("203.0.113.7:51820"))

        // Missing interface fails closed cleanly
        let (noIfaceRtt, noIfaceErr) = ProbeWorker.probeAWGHandshakeSingle(
            targetIP: "203.0.113.7",
            port: 51820,
            iface: nil,
            probeConfig: cfg,
            awgBin: fakeAwg,
            runner: runner
        )
        XCTAssertNil(noIfaceRtt)
        XCTAssertEqual(noIfaceErr, "No physical interface for the AmneziaWG probe")
    }

    // MARK: - C Trampoline Security Checks

    func testTrampolineCompilesCleanlyAndRefusesNonRoot() throws {
        let srcPath = repoRoot.appendingPathComponent("src/vpnguard_gid890_exec.c").path
        let tmpDir = FileManager.default.temporaryDirectory
            .appendingPathComponent("vpnguard-trampoline-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: tmpDir) }
        let outBin = tmpDir.appendingPathComponent("vpnguard-gid890-exec").path

        let runner = BoundedProcess()
        let compile = runner.run("/usr/bin/clang", ["-Wall", "-Wextra", "-Werror", "-O2", "-o", outBin, srcPath], timeout: 15)
        XCTAssertTrue(compile.succeeded, "clang failed: \(compile.stderr)")

        // Must refuse execution when invoked as non-root
        if geteuid() != 0 {
            let execRes = runner.run(outBin, [], timeout: 5)
            XCTAssertNotEqual(execRes.status, 0, "Trampoline must refuse non-root execution")
            XCTAssertTrue(execRes.stderr.contains("root"), "Expected root error, got: \(execRes.stderr)")
        }

        // Source contract: exact drop order and irrevocable root verification
        let source = try String(contentsOfFile: srcPath, encoding: .utf8)
        let setgroupsIdx = try XCTUnwrap(source.range(of: "setgroups(1, groups)")?.lowerBound)
        let setregidIdx = try XCTUnwrap(source.range(of: "setregid(target_gid, target_gid)")?.lowerBound)
        let setreuidIdx = try XCTUnwrap(source.range(of: "setreuid(nobody_uid, nobody_uid)")?.lowerBound)
        XCTAssertLessThan(setgroupsIdx, setregidIdx)
        XCTAssertLessThan(setregidIdx, setreuidIdx)
        XCTAssertTrue(source.contains("getgroups("))
        XCTAssertTrue(source.contains("seteuid(0) == 0 || setuid(0) == 0"))
        XCTAssertTrue(source.contains("getpwnam(\"nobody\")"))
    }

    func testXrayURLProberBatchConfigPinsIPInterfaceAndChains() throws {
        let singleOutbound: [String: JSONValue] = [
            "tag": .string("proxy"),
            "protocol": .string("vless"),
            "settings": .object([
                "vnext": .array([
                    .object([
                        "address": .string("single.example.com"),
                        "port": .int(443),
                        "users": .array([.object(["id": .string("00000000-0000-4000-8000-000000000001"), "encryption": .string("none")])]),
                    ]),
                ]),
            ]),
            "streamSettings": .object([
                "network": .string("tcp"),
                "security": .string("tls"),
                "tlsSettings": .object(["serverName": .string("single.example.com")]),
            ]),
        ]
        let exitOutbound: [String: JSONValue] = [
            "tag": .string("proxy"),
            "protocol": .string("vless"),
            "settings": .object([
                "vnext": .array([
                    .object([
                        "address": .string("exit.example.com"),
                        "port": .int(8443),
                        "users": .array([.object(["id": .string("00000000-0000-4000-8000-000000000002"), "encryption": .string("none")])]),
                    ]),
                ]),
            ]),
            "streamSettings": .object([
                "network": .string("tcp"),
                "security": .string("tls"),
                "tlsSettings": .object(["serverName": .string("exit.example.com")]),
            ]),
        ]
        let relayOutbound: [String: JSONValue] = [
            "tag": .string("proxy"),
            "protocol": .string("vless"),
            "settings": .object([
                "vnext": .array([
                    .object([
                        "address": .string("relay.example.com"),
                        "port": .int(443),
                        "users": .array([.object(["id": .string("00000000-0000-4000-8000-000000000003"), "encryption": .string("none")])]),
                    ]),
                ]),
            ]),
            "streamSettings": .object([
                "network": .string("tcp"),
                "security": .string("tls"),
                "tlsSettings": .object(["serverName": .string("relay.example.com")]),
            ]),
        ]

        let item0 = XrayURLProber.BatchItem(
            input: ProbeServerInput(id: "s0", name: "Single", host: "single.example.com", port: 443, ip: "203.0.113.10"),
            resolvedIP: "203.0.113.10",
            outbounds: [singleOutbound]
        )
        let item1 = XrayURLProber.BatchItem(
            input: ProbeServerInput(id: "s1", name: "Chained", host: "relay.example.com", port: 443, ip: "203.0.113.20"),
            resolvedIP: "203.0.113.20",
            outbounds: [exitOutbound, relayOutbound]
        )

        let cfg = XrayURLProber.buildBatchConfig(items: [item0, item1], ports: [19100, 19101], iface: "en0")

        // Verify inbounds strictly on loopback 127.0.0.1
        let inbounds = cfg["inbounds"]?.arrayValue ?? []
        XCTAssertEqual(inbounds.count, 2)
        XCTAssertEqual(inbounds[0]["listen"]?.stringValue, "127.0.0.1")
        XCTAssertEqual(inbounds[0]["port"]?.intValue, 19100)
        XCTAssertEqual(inbounds[1]["port"]?.intValue, 19101)

        // Verify outbounds: out-0 (pinned IP + en0), out-1 (dialerProxy=relay-1, no iface), relay-1 (pinned IP + en0), block
        let outbounds = cfg["outbounds"]?.arrayValue ?? []
        XCTAssertEqual(outbounds.count, 4)

        let out0 = outbounds[0]
        XCTAssertEqual(out0["tag"]?.stringValue, "out-0")
        XCTAssertEqual(out0["settings"]?["vnext"]?.arrayValue?.first?["address"]?.stringValue, "203.0.113.10")
        XCTAssertEqual(out0["streamSettings"]?["sockopt"]?["interface"]?.stringValue, "en0")
        XCTAssertEqual(out0["streamSettings"]?["tlsSettings"]?["serverName"]?.stringValue, "single.example.com")

        let out1 = outbounds[1]
        XCTAssertEqual(out1["tag"]?.stringValue, "out-1")
        XCTAssertEqual(out1["streamSettings"]?["sockopt"]?["dialerProxy"]?.stringValue, "relay-1")
        XCTAssertNil(out1["streamSettings"]?["sockopt"]?["interface"])
        // Exit keeps its own address, NOT overwritten by relay IP
        XCTAssertEqual(out1["settings"]?["vnext"]?.arrayValue?.first?["address"]?.stringValue, "exit.example.com")

        let relay1 = outbounds[2]
        XCTAssertEqual(relay1["tag"]?.stringValue, "relay-1")
        XCTAssertEqual(relay1["settings"]?["vnext"]?.arrayValue?.first?["address"]?.stringValue, "203.0.113.20")
        XCTAssertEqual(relay1["streamSettings"]?["sockopt"]?["interface"]?.stringValue, "en0")

        XCTAssertEqual(outbounds[3]["protocol"]?.stringValue, "blackhole")

        // If real vpnguard-xray is installed, validate the generated batch config via `run -test -c stdin:`
        let xrayBin = VPNGuardPaths.system.xrayBin
        if FileManager.default.isExecutableFile(atPath: xrayBin) {
            let data = try cfg.encodeData(pretty: false, sortedKeys: false)
            let check = BoundedProcess().run(xrayBin, ["run", "-test", "-c", "stdin:"], stdin: data, timeout: 5)
            XCTAssertTrue(check.succeeded, "xray rejected generated batch config: \(check.stderr)\n\(check.stdout)")
        }
    }

    func testXrayURLProberPreservesImplicitTLSSNIWhenPinningIP() {
        let implicitTLSOutbound: [String: JSONValue] = [
            "tag": .string("proxy"),
            "protocol": .string("vless"),
            "settings": .object([
                "vnext": .array([
                    .object([
                        "address": .string("implicit-sni.example.com"),
                        "port": .int(443),
                        "users": .array([.object(["id": .string("00000000-0000-4000-8000-000000000009"), "encryption": .string("none")])]),
                    ]),
                ]),
            ]),
            "streamSettings": .object([
                "network": .string("ws"),
                "security": .string("tls"),
            ]),
        ]
        let item = XrayURLProber.BatchItem(
            input: ProbeServerInput(id: "s-tls", name: "ImplicitTLS", host: "implicit-sni.example.com", port: 443, ip: "203.0.113.55"),
            resolvedIP: "203.0.113.55",
            outbounds: [implicitTLSOutbound]
        )
        let cfg = XrayURLProber.buildBatchConfig(items: [item], ports: [19200], iface: "en0")
        let out0 = cfg["outbounds"]?.arrayValue?.first
        XCTAssertEqual(out0?["settings"]?["vnext"]?.arrayValue?.first?["address"]?.stringValue, "203.0.113.55")
        XCTAssertEqual(out0?["streamSettings"]?["tlsSettings"]?["serverName"]?.stringValue, "implicit-sni.example.com")
    }

    // MARK: - SubscriptionFetcher argv safety (curl --config -)

    func testSubscriptionFetcherPassesURLAndHeadersViaStdinNeverArgv() throws {
        let box = CaptureBox()
        let runner = StubCommandRunner { _, args, stdin, _ in
            box.set(args: args, stdin: String(decoding: stdin ?? Data(), as: UTF8.self))
            return CommandOutput(
                status: 0,
                stdout: "HTTP/1.1 200 OK\r\nContent-Type: text/plain\r\n\r\nhello"
            )
        }

        let secretURL = "https://sub.example.com/api/v1/secret-path?token=super-secret-token-123"
        let res = SubscriptionFetcher.fetch(
            urlString: secretURL,
            userAgent: "VPNGuard-Test/1.0",
            extraHeaders: [("X-HWID", "deadbeef-hwid-value")],
            runner: runner,
            resolver: { _ in ["203.0.113.42"] }
        )

        let fetched = try res.get()
        XCTAssertEqual(fetched.statusCode, 200)
        XCTAssertEqual(fetched.body, "hello")

        let joinedArgs = box.args.joined(separator: " ")
        XCTAssertTrue(box.args.contains("--config"), "curl must read secrets from --config -")
        XCTAssertFalse(joinedArgs.contains("secret-path"), "URL path must not appear in argv: \(joinedArgs)")
        XCTAssertFalse(joinedArgs.contains("super-secret-token-123"), "Query token must not appear in argv: \(joinedArgs)")
        XCTAssertFalse(joinedArgs.contains("https://"), "Full URL must not appear in argv: \(joinedArgs)")
        XCTAssertFalse(joinedArgs.contains("deadbeef-hwid-value"), "Custom headers must not appear in argv: \(joinedArgs)")
        XCTAssertFalse(joinedArgs.contains("VPNGuard-Test"), "User-Agent must not appear in argv: \(joinedArgs)")

        XCTAssertTrue(box.stdin.contains("url = \"\(secretURL)\""))
        XCTAssertTrue(box.stdin.contains("user-agent = \"VPNGuard-Test/1.0\""))
        XCTAssertTrue(box.stdin.contains("header = \"X-HWID: deadbeef-hwid-value\""))
    }
}
