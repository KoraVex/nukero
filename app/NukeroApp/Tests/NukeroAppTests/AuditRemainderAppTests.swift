import Carbon
import Foundation
@testable import NukeroApp
import NukeroSchema
import XCTest

final class AuditRemainderAppTests: XCTestCase {
    // MARK: - Deep links

    func testDeepLinkShowsHostInPunycodeNotPercentEncoding() throws {
        // Cyrillic "а" in "аpple.com" is a homograph of Latin "a".
        let sub = "https://\u{0430}pple.com/sub/abc"
        let link = try XCTUnwrap(URL(string: "nukero://import?url=" + sub.addingPercentEncoding(withAllowedCharacters: .alphanumerics)!))
        let parsed = try XCTUnwrap(DeepLinkParser.parse(link))
        XCTAssertEqual(parsed.displayHost, "xn--pple-43d.com")
        XCTAssertFalse(parsed.displayHost.contains("%"))

        XCTAssertEqual(DeepLinkParser.displayHost(fromURIString: "vless://uuid@%D0%BF%D1%80%D0%B8%D0%BC%D0%B5%D1%80.%D1%80%D1%84:443?x=1"), "xn--e1afmkfd.xn--p1ai")
        XCTAssertEqual(DeepLinkParser.displayHost(fromURIString: "https://Example.COM:8443/x"), "example.com")
        XCTAssertEqual(DeepLinkParser.displayHost(fromURIString: "trojan://p@[2001:db8::1]:443"), "[2001:db8::1]")
        XCTAssertNil(DeepLinkParser.displayHost(fromURIString: "https://exa mple.com/"))
    }

    func testDeepLinkInboxPresentsOnlyWhenIdleAndFresh() throws {
        let url = try XCTUnwrap(URL(string: "nukero://import?url=https%3A%2F%2Fexample.com%2Fsub"))
        let t0 = Date(timeIntervalSince1970: 1_000)
        var inbox = DeepLinkInbox()
        XCTAssertEqual(inbox.take(now: t0, isBusy: false), .none)

        inbox.receive(url, at: t0)
        XCTAssertEqual(inbox.take(now: t0, isBusy: true), .discardedBusy)
        XCTAssertEqual(inbox.take(now: t0, isBusy: false), .none, "a discarded link must not resurface later")

        inbox.receive(url, at: t0)
        XCTAssertEqual(inbox.take(now: t0.addingTimeInterval(DeepLinkInbox.maxAge + 1), isBusy: false), .discardedStale)

        inbox.receive(url, at: t0)
        XCTAssertEqual(inbox.take(now: t0.addingTimeInterval(1), isBusy: false), .present(url))
        XCTAssertEqual(inbox.take(now: t0.addingTimeInterval(2), isBusy: false), .none)
    }

    // MARK: - Hotkey

    func testHotkeyShortcutRequiresARealModifier() throws {
        XCTAssertNil(HotkeyShortcut.from(keyCode: UInt16(kVK_ANSI_V), command: false, option: false, control: false, shift: true, characters: "V"))
        XCTAssertNil(HotkeyShortcut.from(keyCode: UInt16(kVK_Command), command: true, option: false, control: false, shift: false, characters: ""))

        let s = try XCTUnwrap(HotkeyShortcut.from(keyCode: UInt16(kVK_ANSI_A), command: true, option: false, control: true, shift: true, characters: "a"))
        XCTAssertEqual(s.keyCode, 0, "key code 0 (A) is a valid key")
        XCTAssertEqual(s.modifiers, UInt32(cmdKey | controlKey | shiftKey))
        XCTAssertEqual(s.display, "⌃⇧⌘A")

        let f5 = try XCTUnwrap(HotkeyShortcut.from(keyCode: UInt16(kVK_F5), command: false, option: true, control: false, shift: false, characters: nil))
        XCTAssertEqual(f5.display, "⌥F5")
        XCTAssertEqual(HotkeyShortcut.default.display, "⌃⌥⌘V")
    }

    // MARK: - Rule profiles

    func testBuiltInProfilesChangeOnlyPresets() throws {
        let current = UserRules(
            apps: [],
            domains: [DomainRule(domain: "corp.example.com", action: .proxy)],
            ipRules: [IPRule(cidr: "203.0.113.0/24", action: .direct)],
            presets: PresetsConfig(aiServicesProxy: true, ruDirect: true, blockQuic: true, udpProxy: true, blockAds: false),
            dns: .default
        )
        let allVPN = try XCTUnwrap(RuleProfilesStore.builtInProfiles.first { $0.id == "builtin-all-vpn" })
        let next = allVPN.applied(to: current)
        XCTAssertEqual(next.domains, current.domains, "a mode must not wipe the user's domain rules")
        XCTAssertEqual(next.ipRules, current.ipRules)
        XCTAssertFalse(next.presets.ruDirect)
        XCTAssertTrue(allVPN.matches(next))

        let custom = RuleProfile(name: "Snapshot", rules: next)
        XCTAssertEqual(custom.applied(to: current), next, "custom profiles are full snapshots")
    }

    func testRuleProfileIdsNeverBecomePaths() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vg-prof-\(UUID().uuidString)", isDirectory: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = RuleProfilesStore(directoryURL: dir.appendingPathComponent("nested/profiles", isDirectory: true))
        let hostile = RuleProfile(id: "../../escape", name: "  X  ", rules: RuleProfilesStore.builtInProfiles[0].rules)
        let stored = try store.saveCustom(hostile)
        XCTAssertNotEqual(stored.id, hostile.id)
        XCTAssertTrue(RuleProfilesStore.isSafeId(stored.id))
        XCTAssertEqual(stored.name, "X")
        XCTAssertFalse(FileManager.default.fileExists(atPath: dir.appendingPathComponent("escape.json").path))
        XCTAssertEqual(store.loadCustom().count, 1)
        XCTAssertThrowsError(try store.importProfileJSON(Data(count: RuleProfilesStore.maxImportBytes + 1)))
    }

    // MARK: - Private export files

    func testPrivateFileWriterReplacesWorldReadableFileWith0600() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vg-priv-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let url = dir.appendingPathComponent("server.conf")
        try Data("old".utf8).write(to: url)
        try FileManager.default.setAttributes([.posixPermissions: 0o644], ofItemAtPath: url.path)

        try PrivateFileWriter.write(Data("PrivateKey = secret".utf8), to: url)
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        XCTAssertEqual((attrs[.posixPermissions] as? NSNumber)?.intValue, 0o600)
        XCTAssertEqual(try String(contentsOf: url, encoding: .utf8), "PrivateKey = secret")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: dir.path), ["server.conf"])
    }
}
