import BypassProbeCore
import CoreRuntime
import Foundation
@testable import ServerCore
import StateCore
import NukeroSchema
import XCTest

private struct OfflineTLSProber: BypassProbing {
    func resolveHostIPv4(_ host: String) -> [String] { ["203.0.113.10"] }
    func physicalDefaultInterface() -> String? { "en0" }
}

/// Xray 26.11.9 removed `tlsSettings.allowInsecure: true` (hard error at `run` and `-test`).
final class TLSVerificationTests: XCTestCase {
    private let pin = "3d3faa4b3ba83b32b859888d7ee2932da008cbbcd08d6345648c808266660b8f"
    private let pin2 = String(repeating: "ab", count: 32)
    private var colonUpperPin: String {
        stride(from: 0, to: 64, by: 2).map { i -> String in
            let a = pin.index(pin.startIndex, offsetBy: i)
            return String(pin[a...pin.index(after: a)]).uppercased()
        }.joined(separator: ":")
    }
    private let p = OfflineTLSProber()

    private func tls(_ profile: [String: JSONValue]) -> [String: JSONValue]? {
        profile["xrayConfig"]?["outbounds"]?.arrayValue?.first?["streamSettings"]?["tlsSettings"]?.objectValue
    }

    private var hasXray: Bool { FileManager.default.isExecutableFile(atPath: "/usr/local/libexec/nukero-xray") }

    // MARK: - Pin syntax (what Xray 26.11.9 accepts: hex in any case, colons, comma lists)

    func testPinsAreCanonicalisedAndForeignFormatsRejected() throws {
        XCTAssertEqual(try TLSPinning.normalizePins(pin.uppercased()), pin)
        XCTAssertEqual(try TLSPinning.normalizePins(colonUpperPin), pin)
        XCTAssertEqual(try TLSPinning.normalizePins(" \(pin) , \(pin2),\(pin) "), "\(pin),\(pin2)")
        let base64 = Data((0..<32).map { UInt8($0) }).base64EncodedString()
        for bad in ["", "abc", String(pin.dropLast()), pin + "0", "zz" + pin.dropFirst(2), base64, "\(pin),", "\(pin)~\(pin2)"] {
            XCTAssertThrowsError(try TLSPinning.normalizePins(bad), bad)
        }
        let nine = Array(repeating: pin, count: 9).enumerated()
            .map { String(format: "%02x", $0.offset) + $0.element.dropFirst(2) }.joined(separator: ",")
        XCTAssertThrowsError(try TLSPinning.normalizePins(nine))

        XCTAssertEqual(try TLSPinning.normalizeNames("A.Example.com, *.example.org"), "a.example.com,*.example.org")
        for bad in ["", "a..b", "-a.example.com", "a_b.example.com", "a.example.com,"] {
            XCTAssertThrowsError(try TLSPinning.normalizeNames(bad), bad)
        }
    }

    // MARK: - Share links

    func testInsecureLinkWithoutPinKeepsVerificationOn() throws {
        let profile = try VlessURIParser.parse(
            "vless://11111111-1111-4111-8111-111111111111@203.0.113.10:443?security=tls&sni=a.example.com&allowInsecure=1#A",
            prober: p
        )
        let t = try XCTUnwrap(tls(profile))
        XCTAssertNil(t["allowInsecure"])
        XCTAssertNil(t["pinnedPeerCertSha256"])
        XCTAssertNil(profile["allowInsecure"])
        XCTAssertEqual(profile["tlsInsecureIgnored"]?.boolValue, true)
        XCTAssertEqual(profile["tlsPinned"]?.boolValue, false)
        if hasXray {
            let res = XrayConfigBuilder.validateConfig(try XCTUnwrap(profile["xrayConfig"]?.objectValue))
            XCTAssertTrue(res.ok, res.message)
        }
    }

    func testPinnedLinkUsesPinnedPeerCertSha256() throws {
        let profile = try VlessURIParser.parse(
            "vless://11111111-1111-4111-8111-111111111111@203.0.113.10:443?security=tls&sni=a.example.com&insecure=1&pcs=\(colonUpperPin)&vcn=B.example.com#A",
            prober: p
        )
        let t = try XCTUnwrap(tls(profile))
        XCTAssertEqual(t["pinnedPeerCertSha256"]?.stringValue, pin)
        XCTAssertEqual(t["verifyPeerCertByName"]?.stringValue, "b.example.com")
        XCTAssertNil(t["allowInsecure"])
        XCTAssertEqual(profile["tlsPinned"]?.boolValue, true)
        XCTAssertEqual(profile["tlsInsecureIgnored"]?.boolValue, false, "the pin is what admits the self-signed certificate")
        if hasXray {
            let res = XrayConfigBuilder.validateConfig(try XCTUnwrap(profile["xrayConfig"]?.objectValue))
            XCTAssertTrue(res.ok, res.message)
        }

        XCTAssertThrowsError(try VlessURIParser.parse(
            "vless://11111111-1111-4111-8111-111111111111@203.0.113.10:443?security=tls&pcs=nothex#A", prober: p
        ))
        // REALITY has no certificate chain to pin: the parameters are not applied there.
        let reality = try VlessURIParser.parse(
            "vless://11111111-1111-4111-8111-111111111111@203.0.113.10:443?security=reality&pbk=PUBKEY&sni=a.example.com&pcs=nothex&insecure=1#R",
            prober: p
        )
        XCTAssertEqual(reality["tlsInsecureIgnored"]?.boolValue, false)
    }

    func testHysteria2PinAndInsecure() throws {
        let pinned = try Hysteria2URIParser.parse(
            "hy2://auth@203.0.113.77:443?sni=hy2.example.com&insecure=1&pinSHA256=\(colonUpperPin)#P", prober: p
        )
        XCTAssertEqual(tls(pinned)?["pinnedPeerCertSha256"]?.stringValue, pin)
        XCTAssertNil(tls(pinned)?["allowInsecure"])
        XCTAssertEqual(pinned["tlsPinned"]?.boolValue, true)

        let bare = try Hysteria2URIParser.parse("hy2://auth@203.0.113.77:443?sni=hy2.example.com&insecure=1#I", prober: p)
        XCTAssertNil(tls(bare)?["allowInsecure"])
        XCTAssertEqual(bare["tlsInsecureIgnored"]?.boolValue, true)
        if hasXray {
            for profile in [pinned, bare] {
                let res = XrayConfigBuilder.validateConfig(try XCTUnwrap(profile["xrayConfig"]?.objectValue))
                XCTAssertTrue(res.ok, res.message)
            }
        }
    }

    func testTrojanAndVmessCarryTheFlags() throws {
        let trojan = try TrojanURIParser.parse("trojan://secret@203.0.113.10:443?sni=a.example.com&allowInsecure=1#T", prober: p)
        XCTAssertNil(tls(trojan)?["allowInsecure"])
        XCTAssertEqual(trojan["tlsInsecureIgnored"]?.boolValue, true)

        let vmessJSON = #"{"v":"2","ps":"V","add":"203.0.113.10","port":"443","id":"11111111-1111-4111-8111-111111111111","aid":"0","net":"tcp","type":"none","tls":"tls","sni":"a.example.com","skip-cert-verify":"true","pcs":"\#(pin)"}"#
        let vmess = try VmessURIParser.parse("vmess://" + Data(vmessJSON.utf8).base64EncodedString(), prober: p)
        XCTAssertEqual(tls(vmess)?["pinnedPeerCertSha256"]?.stringValue, pin)
        XCTAssertEqual(vmess["tlsPinned"]?.boolValue, true)
        XCTAssertEqual(vmess["tlsInsecureIgnored"]?.boolValue, false)
    }

    // MARK: - Xray JSON import (custom JSON, subscriptions, vpn:// keys, backups)

    func testXrayJSONImportStripsInsecureAndValidatesPins() throws {
        func cfg(_ tls: [String: JSONValue]) -> [String: JSONValue] {
            ["outbounds": .array([.object([
                "protocol": .string("vless"),
                "settings": .object(["vnext": .array([.object([
                    "address": .string("203.0.113.10"), "port": .int(443),
                    "users": .array([.object(["id": .string("11111111-1111-4111-8111-111111111111"), "encryption": .string("none")])]),
                ])])]),
                "streamSettings": .object(["network": .string("tcp"), "security": .string("tls"), "tlsSettings": .object(tls)]),
            ])])]
        }
        let insecure = try ServerProfileBuilder.parseXrayServerJSON(
            cfg(["serverName": .string("a.example.com"), "allowInsecure": .string("1")]), prober: p
        )
        XCTAssertNil(tls(insecure)?["allowInsecure"])
        XCTAssertEqual(insecure["tlsInsecureIgnored"]?.boolValue, true)

        let keepsFalse = try ServerProfileBuilder.parseXrayServerJSON(
            cfg(["serverName": .string("a.example.com"), "allowInsecure": .bool(false)]), prober: p
        )
        XCTAssertEqual(tls(keepsFalse)?["allowInsecure"], .bool(false), "false is still valid in Xray 26 and left alone")
        XCTAssertEqual(keepsFalse["tlsInsecureIgnored"]?.boolValue, false)

        XCTAssertThrowsError(try ServerProfileBuilder.parseXrayServerJSON(
            cfg(["serverName": .string("a.example.com"), "pinnedPeerCertSha256": .array([.string(pin)])]), prober: p
        ), "an array is not Xray's format: a clear import error, not a generic Xray failure")
    }

    // MARK: - Stored profiles and the daemon config

    func testStoredInsecureProfileIsMigratedOnceAndStaysFlagged() throws {
        let root = FileManager.default.temporaryDirectory.appendingPathComponent("nukero-tls-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let paths = NukeroPaths.under(root: root.path)
        try FileManager.default.createDirectory(
            atPath: (paths.serversFilePath as NSString).deletingLastPathComponent, withIntermediateDirectories: true
        )

        var legacy = try VlessURIParser.parse(
            "vless://11111111-1111-4111-8111-111111111111@203.0.113.10:443?security=tls&sni=a.example.com#Old", prober: p
        )
        // What v1.4.x and earlier stored for `allowInsecure=1`.
        legacy.removeValue(forKey: TLSVerification.pinnedKey)
        legacy.removeValue(forKey: TLSVerification.insecureIgnoredKey)
        legacy["allowInsecure"] = .bool(true)
        var xc = try XCTUnwrap(legacy["xrayConfig"]?.objectValue)
        var outs = try XCTUnwrap(xc["outbounds"]?.arrayValue)
        var out = try XCTUnwrap(outs[0].objectValue)
        var stream = try XCTUnwrap(out["streamSettings"]?.objectValue)
        var t = try XCTUnwrap(stream["tlsSettings"]?.objectValue)
        t["allowInsecure"] = .bool(true)
        stream["tlsSettings"] = .object(t); out["streamSettings"] = .object(stream); outs[0] = .object(out)
        xc["outbounds"] = .array(outs); legacy["xrayConfig"] = .object(xc)
        let id = try XCTUnwrap(legacy["id"]?.stringValue)
        try JSONValue.object(["activeId": .string(id), "servers": .array([.object(legacy)])])
            .encodeData(pretty: true, sortedKeys: false)
            .write(to: URL(fileURLWithPath: paths.serversFilePath))

        try ServerStore.migrate(paths: paths)
        let store = try ServerStore.load(paths: paths)
        let migrated = try XCTUnwrap(store["servers"]?.arrayValue?.first?.objectValue)
        XCTAssertNil(tls(migrated)?["allowInsecure"])
        XCTAssertNil(migrated["allowInsecure"])
        XCTAssertEqual(migrated["tlsInsecureIgnored"]?.boolValue, true)

        let onDisk = try Data(contentsOf: URL(fileURLWithPath: paths.serversFilePath))
        XCTAssertFalse(String(decoding: onDisk, as: UTF8.self).contains("\"allowInsecure\" : true"), "migration is persisted")
        try ServerStore.migrate(paths: paths)
        XCTAssertEqual(try Data(contentsOf: URL(fileURLWithPath: paths.serversFilePath)), onDisk, "idempotent: no rewrite")
        let reloaded = try XCTUnwrap(try ServerStore.load(paths: paths)["servers"]?.arrayValue?.first?.objectValue)
        XCTAssertEqual(reloaded["tlsInsecureIgnored"]?.boolValue, true, "the flag is the only record left and must stick")

        let listed = try ServerCommands.listServers(paths: paths).first
        XCTAssertEqual(listed?["tlsInsecureIgnored"]?.boolValue, true)
        XCTAssertNil(listed?["allowInsecure"])
    }

    func testDaemonNormalizationNeverHandsXrayAllowInsecure() throws {
        var cfg: [String: JSONValue] = [
            "outbounds": .array([.object([
                "protocol": .string("trojan"),
                "streamSettings": .object([
                    "security": .string("tls"),
                    "tlsSettings": .object(["serverName": .string("a.example.com"), "allowInsecure": .bool(true)]),
                ]),
            ])]),
        ]
        XCTAssertTrue(XrayConfigBuilder.normalizeDaemonConfig(&cfg))
        XCTAssertNil(cfg["outbounds"]?.arrayValue?.first?["streamSettings"]?["tlsSettings"]?["allowInsecure"])
    }

    /// Contract: no parser emits `allowInsecure` into a profile or a TLS config any more.
    func testNoSourceEmitsAllowInsecure() throws {
        let src = URL(fileURLWithPath: #filePath).deletingLastPathComponent()
            .deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("Sources")
        let files = FileManager.default.enumerator(at: src, includingPropertiesForKeys: nil)?
            .compactMap { $0 as? URL }.filter { $0.pathExtension == "swift" } ?? []
        XCTAssertFalse(files.isEmpty)
        for file in files {
            let text = try String(contentsOf: file, encoding: .utf8)
            XCTAssertFalse(text.contains("\"allowInsecure\": .bool("), "\(file.lastPathComponent) emits allowInsecure")
            XCTAssertFalse(text.contains("[\"allowInsecure\"] ="), "\(file.lastPathComponent) writes allowInsecure")
        }
    }
}
