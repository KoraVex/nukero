import XCTest
import Observation
import CryptoKit
@testable import NukeroApp

final class NukeroAppTests: XCTestCase {

    /// UI text is pinned to Russian (the source language) so the machine's language never matters.
    override class func setUp() {
        super.setUp()
        L10n.overrideForTesting("ru")
    }
    func testVlessParserRealityValid() {
        let uri = "vless://11111111-1111-4111-8111-111111111111@203.0.113.10:8443?security=reality&type=tcp&flow=xtls-rprx-vision&pbk=abc123&sni=www.example.com#Example%20Server"
        let result = VlessPreviewParser.parse(uri: uri)
        switch result {
        case .success(let preview):
            XCTAssertEqual(preview.name, "Example Server")
            XCTAssertEqual(preview.host, "203.0.113.10")
            XCTAssertEqual(preview.port, 8443)
            XCTAssertEqual(preview.transport, "tcp")
            XCTAssertEqual(preview.security, "reality")
            XCTAssertEqual(preview.sni, "www.example.com")
            XCTAssertEqual(preview.flow, "xtls-rprx-vision")
        case .failure(let err):
            XCTFail("Unexpected parse failure: \(err)")
        }
    }

    func testVlessParserRejectsInvalidPort() {
        let uri = "vless://11111111-1111-4111-8111-111111111111@203.0.113.10:99999?security=tls#BadPort"
        let result = VlessPreviewParser.parse(uri: uri)
        if case .success = result {
            XCTFail("Expected invalid port 99999 to fail")
        }
    }

    func testVlessParserJsonOutbound() {
        let json = """
        {
          "remarks": "India XHTTP",
          "outbounds": [{
            "protocol": "vless",
            "settings": { "vnext": [{ "address": "203.0.113.20", "port": 443, "users": [{"id": "00000000-0000-4000-8000-000000000002"}] }] },
            "streamSettings": { "network": "xhttp", "security": "tls", "tlsSettings": {"serverName": "cdn.example.com"} }
          }]
        }
        """
        let result = VlessPreviewParser.parse(uri: json)
        switch result {
        case .success(let preview):
            XCTAssertEqual(preview.name, "India XHTTP")
            XCTAssertEqual(preview.host, "203.0.113.20")
            XCTAssertEqual(preview.transport, "xhttp")
            XCTAssertEqual(preview.sni, "cdn.example.com")
        case .failure(let err):
            XCTFail("Unexpected JSON parse failure: \(err)")
        }
    }

    func testClashConnectionHelpers() {
        let meta = ClashMetadata(
            network: "tcp",
            destinationIP: "1.1.1.1",
            destinationPort: "443",
            host: "api.anthropic.com",
            processPath: "/Applications/Claude.app/Contents/MacOS/Claude"
        )
        let conn = ClashConnection(
            id: "1",
            metadata: meta,
            upload: 100,
            download: 200,
            start: "2026-11-25T12:00:00Z",
            chains: ["xray-upstream"]
        )
        XCTAssertTrue(conn.isProxy)
        XCTAssertEqual(conn.processName, "Claude")
        XCTAssertEqual(conn.destinationDisplay, "api.anthropic.com:443")
    }

    func testSystemStatusDecodesWithAndWithoutPauseUntil() throws {
        let baseJson = """
        {
          "isProtectionOn": false,
          "pfEnabled": false,
          "pfRulesCount": 0,
          "pfBlockedPackets": 0,
          "xrayRunning": { "running": true, "pid": 123, "gid": "889", "user": "_nukero_proxy" },
          "singboxRunning": { "running": false, "pid": null, "gid": null, "user": null },
          "utunInterface": null,
          "exitIp": null,
          "exitLocation": null,
          "relayIp": null,
          "activeServerId": null,
          "activeServerName": null,
          "clashApiUrl": "127.0.0.1:9090",
          "clashApiSecret": "abc"
        }
        """
        let statusWithout = try JSONDecoder().decode(SystemStatus.self, from: Data(baseJson.utf8))
        XCTAssertNil(statusWithout.pauseUntil)

        let withPauseJson = baseJson.replacingOccurrences(of: "\"clashApiSecret\": \"abc\"", with: "\"clashApiSecret\": \"abc\",\n  \"pauseUntil\": 1800000300")
        let statusWith = try JSONDecoder().decode(SystemStatus.self, from: Data(withPauseJson.utf8))
        XCTAssertEqual(statusWith.pauseUntil, 1800000300)

        // Advisory warnings: absent fields decode to none; present ones merge network-first, deduplicated.
        XCTAssertEqual(statusWithout.advisoryWarnings, [])
        let warnedJson = baseJson.replacingOccurrences(
            of: "\"clashApiSecret\": \"abc\"",
            with: "\"clashApiSecret\": \"abc\",\n  \"networkWarnings\": [\"ipv6-only\"],\n  \"dnsWarnings\": [\"dns-a\", \"ipv6-only\", \"\"]"
        )
        let warned = try JSONDecoder().decode(SystemStatus.self, from: Data(warnedJson.utf8))
        XCTAssertEqual(warned.advisoryWarnings, ["ipv6-only", "dns-a"])
    }

    func testCanonicalProcessTargetAndDomainHelpers() {
        let nested = NukeroViewModel.canonicalProcessTarget(
            from: "/Applications/Cursor.app/Contents/Frameworks/Cursor Helper.app/Contents/MacOS/Cursor Helper"
        )
        XCTAssertEqual(nested.name, "Cursor")
        XCTAssertEqual(nested.path, "/Applications/Cursor.app")

        let cli = NukeroViewModel.canonicalProcessTarget(from: "/opt/homebrew/bin/node")
        XCTAssertEqual(cli.name, "node")
        XCTAssertEqual(cli.path, "/opt/homebrew/bin/node")

        XCTAssertTrue(NukeroViewModel.isValidDomainHost("api.anthropic.com"))
        XCTAssertFalse(NukeroViewModel.isValidDomainHost("1.1.1.1"))
        XCTAssertFalse(NukeroViewModel.isValidDomainHost("—"))
        XCTAssertEqual(NukeroViewModel.rootDomain(from: "api.anthropic.com"), "anthropic.com")
        XCTAssertNil(NukeroViewModel.rootDomain(from: "anthropic.com"))
    }

    func testDiagnosticsSnapshotDecoding() throws {
        let jsonWithoutNetwatch = """
        {
          "generatedAt": "2026-11-25T18:00:00Z",
          "logs": { "singbox": "ok", "xray": "ok", "pf": "ok" },
          "system": { "pfRules": "pass", "dns": "nameserver", "utun": "utun99" }
        }
        """
        let snapLegacy = try JSONDecoder().decode(DiagnosticsLogsSnapshot.self, from: Data(jsonWithoutNetwatch.utf8))
        XCTAssertEqual(snapLegacy.logs.singbox, "ok")
        XCTAssertNil(snapLegacy.logs.netwatch)
        XCTAssertEqual(snapLegacy.system.utun, "utun99")

        let jsonWithNetwatch = """
        {
          "generatedAt": "2026-11-25T18:05:00Z",
          "logs": { "singbox": "ok", "xray": "ok", "pf": "ok", "netwatch": "netwatch started" },
          "system": { "pfRules": "pass", "dns": "nameserver", "utun": "utun99" }
        }
        """
        let snap = try JSONDecoder().decode(DiagnosticsLogsSnapshot.self, from: Data(jsonWithNetwatch.utf8))
        XCTAssertEqual(snap.logs.netwatch, "netwatch started")
    }

    func testServerPingAndUpdateCheckDecoding() throws {
        let pingJson = """
        [
          {"id": "s1", "name": "Fast", "host": "203.0.113.10", "ip": "203.0.113.10", "port": 443, "latencyMs": 32, "reachable": true, "error": null},
          {"id": "s2", "name": "Down", "host": "203.0.113.20", "ip": "203.0.113.20", "port": 443, "latencyMs": null, "reachable": false, "error": "timed out"}
        ]
        """
        let pings = try JSONDecoder().decode([ServerPingResult].self, from: Data(pingJson.utf8))
        XCTAssertEqual(pings.count, 2)
        XCTAssertTrue(pings[0].reachable)
        XCTAssertEqual(pings[0].latencyMs, 32)
        XCTAssertFalse(pings[1].reachable)

        let updJson = """
        {
          "updateAvailable": false,
          "backendUpdateNeeded": false,
          "frontendUpdateNeeded": false,
          "remoteAheadCount": 0,
          "localDirty": false,
          "headCommit": "8fc61f4",
          "installedBackendHash": "abcdef123456",
          "currentBackendHash": "abcdef123456",
          "installedFrontendHash": "123456abcdef",
          "currentFrontendHash": "123456abcdef"
        }
        """
        let upd = try JSONDecoder().decode(UpdateCheckResult.self, from: Data(updJson.utf8))
        XCTAssertFalse(upd.updateAvailable)
        XCTAssertEqual(upd.headCommit, "8fc61f4")
    }

    func testVGFormattersAndByteFormatter() {
        XCTAssertEqual(ByteFormatter.formatSpeed(0), "0 Б/с")
        XCTAssertEqual(ByteFormatter.format(512), "512 Б")
        XCTAssertEqual(ByteFormatter.formatSpeed(2048), "2.0 КБ/с")

        XCTAssertEqual(VGFormatters.formatPID(40868), "40868")
        XCTAssertEqual(VGFormatters.formatPID(nil), "—")

        XCTAssertEqual(VGFormatters.formatProtocol("xhttp"), "XHTTP")
        XCTAssertEqual(VGFormatters.formatProtocol("reality"), "Reality")
        XCTAssertEqual(VGFormatters.formatProtocol("tls"), "TLS")

        let ansi = "\u{001B}[32mINFO\u{001B}[0m connected"
        XCTAssertEqual(VGFormatters.stripANSI(ansi), "INFO connected")
    }

    func testGitHubReleaseSemanticVersionComparisonAndDecoding() throws {
        XCTAssertEqual(GitHubReleaseUpdater.compareSemanticVersions("3.1.0", "3.0.0"), 1)
        XCTAssertEqual(GitHubReleaseUpdater.compareSemanticVersions("3.0.0", "3.0.0"), 0)
        XCTAssertEqual(GitHubReleaseUpdater.compareSemanticVersions("3.0.10", "3.0.2"), 1)
        XCTAssertEqual(GitHubReleaseUpdater.compareSemanticVersions("2.9.9", "3.0.0"), -1)

        // Pre-release SemVer 2.0.0 precedence: 3.1.0-beta.1 < 3.1.0
        XCTAssertEqual(GitHubReleaseUpdater.compareSemanticVersions("3.1.0-beta.1", "3.1.0"), -1)
        XCTAssertEqual(GitHubReleaseUpdater.compareSemanticVersions("3.1.0", "3.1.0-beta.1"), 1)
        XCTAssertEqual(GitHubReleaseUpdater.compareSemanticVersions("3.1.0-alpha.1", "3.1.0-beta.1"), -1)
        XCTAssertEqual(GitHubReleaseUpdater.compareSemanticVersions("3.1.0-beta.2", "3.1.0-beta.10"), -1)
        XCTAssertEqual(GitHubReleaseUpdater.compareSemanticVersions("3.1.0-alpha", "3.1.0-alpha.1"), -1)
        XCTAssertEqual(GitHubReleaseUpdater.compareSemanticVersions("3.1.0-beta.1", "3.0.9"), 1)
        XCTAssertEqual(GitHubReleaseUpdater.compareSemanticVersions("v3.1.0+build.42", "3.1.0"), 0)

        let json = """
        {
          "tag_name": "v3.1.0",
          "name": "Nukero v3.1.0",
          "html_url": "https://github.com/KoraVex/nukero/releases/tag/v3.1.0",
          "assets": [
            { "name": "Nukero-macos-arm64.zip", "browser_download_url": "https://example.com/app.zip", "size": 5200000 },
            { "name": "Nukero-macos-arm64.zip.sha256", "browser_download_url": "https://example.com/app.zip.sha256", "size": 90 }
          ]
        }
        """
        let release = try JSONDecoder().decode(GitHubReleaseInfo.self, from: Data(json.utf8))
        XCTAssertEqual(release.cleanVersion, "3.1.0")
        XCTAssertEqual(release.zipAsset?.name, "Nukero-macos-arm64.zip")
        XCTAssertEqual(release.sha256Asset?.name, "Nukero-macos-arm64.zip.sha256")

        // Verify Ed25519 signature helper
        let priv = Curve25519.Signing.PrivateKey()
        let pubB64 = priv.publicKey.rawRepresentation.base64EncodedString()
        let payload = Data("Nukero release archive".utf8)
        let sig = try priv.signature(for: payload).base64EncodedString()
        XCTAssertTrue(GitHubReleaseUpdater.verifyEd25519Signature(data: payload, signatureBase64: sig, publicKeyBase64: pubB64))
        XCTAssertFalse(GitHubReleaseUpdater.verifyEd25519Signature(data: Data("tampered".utf8), signatureBase64: sig, publicKeyBase64: pubB64))
    }

    func testReleaseSignatureAcceptsAnyTrustedKeyAndRejectsOthers() throws {
        let primary = Curve25519.Signing.PrivateKey()
        let backup = Curve25519.Signing.PrivateKey()
        let stranger = Curve25519.Signing.PrivateKey()
        let trusted = [primary, backup].map { $0.publicKey.rawRepresentation.base64EncodedString() }
        let payload = Data("Nukero release archive".utf8)

        let signedByBackup = try backup.signature(for: payload).base64EncodedString()
        XCTAssertTrue(GitHubReleaseUpdater.verifyReleaseSignature(data: payload, signatureBase64: signedByBackup, trustedKeysBase64: trusted))
        XCTAssertFalse(GitHubReleaseUpdater.verifyReleaseSignature(data: Data("tampered".utf8), signatureBase64: signedByBackup, trustedKeysBase64: trusted))

        let signedByStranger = try stranger.signature(for: payload).base64EncodedString()
        XCTAssertFalse(GitHubReleaseUpdater.verifyReleaseSignature(data: payload, signatureBase64: signedByStranger, trustedKeysBase64: trusted))
        XCTAssertFalse(GitHubReleaseUpdater.verifyReleaseSignature(data: payload, signatureBase64: signedByBackup, trustedKeysBase64: []))

        // Every shipped key must be a valid 32-byte Ed25519 key and distinct from the others.
        let shipped = GitHubReleaseUpdater.trustedPublicKeysBase64
        XCTAssertEqual(Set(shipped).count, shipped.count)
        for key in shipped {
            let raw = try XCTUnwrap(Data(base64Encoded: key))
            XCTAssertNoThrow(try Curve25519.Signing.PublicKey(rawRepresentation: raw))
        }
    }

    func testProtectionStateInvariantsAndUpdateFetchFailedDecoding() throws {
        XCTAssertFalse(ProtectionState.off.isProtectionActive)
        XCTAssertFalse(ProtectionState.off.isTogglingPower)

        XCTAssertFalse(ProtectionState.turningOn.isProtectionActive)
        XCTAssertTrue(ProtectionState.turningOn.isTogglingPower)

        let loadingState = ProtectionState.on(exitIP: .loading)
        XCTAssertTrue(loadingState.isProtectionActive)
        XCTAssertFalse(loadingState.isTogglingPower)
        XCTAssertTrue(loadingState.isResolvingExitIP)

        let resolvedState = ProtectionState.on(exitIP: .resolved("203.0.113.1"))
        XCTAssertTrue(resolvedState.isProtectionActive)
        XCTAssertFalse(resolvedState.isResolvingExitIP)

        let updJson = """
        {
          "updateAvailable": false,
          "backendUpdateNeeded": false,
          "frontendUpdateNeeded": false,
          "remoteAheadCount": 0,
          "localDirty": false,
          "headCommit": "ba4d92c",
          "installedBackendHash": "abcdef123456",
          "currentBackendHash": "abcdef123456",
          "installedFrontendHash": "123456abcdef",
          "currentFrontendHash": "123456abcdef",
          "fetchFailed": true
        }
        """
        let upd = try JSONDecoder().decode(UpdateCheckResult.self, from: Data(updJson.utf8))
        XCTAssertEqual(upd.fetchFailed, true)
    }

    func testClashConnectionSnapshotDecodesNullConnections() throws {
        let json = """
        {
          "downloadTotal": 1024,
          "uploadTotal": 256,
          "connections": null,
          "memory": 4096
        }
        """
        let snap = try JSONDecoder().decode(ClashConnectionSnapshot.self, from: Data(json.utf8))
        XCTAssertEqual(snap.downloadTotal, 1024)
        XCTAssertEqual(snap.uploadTotal, 256)
        XCTAssertTrue(snap.connections.isEmpty)
        XCTAssertEqual(snap.memory, 4096)
    }

    func testProtectionStateTunnelRecoveringAndDomainValidation() {
        let recovering = ProtectionState.tunnelRecovering
        XCTAssertFalse(recovering.isProtectionActive)
        XCTAssertTrue(recovering.isKillSwitchArmed)
        XCTAssertTrue(recovering.isTunnelRecovering)
        XCTAssertFalse(recovering.isTogglingPower)

        XCTAssertTrue(NukeroViewModel.isValidDomainHost("example.com"))
        XCTAssertTrue(NukeroViewModel.isValidDomainHost("sub.domain.ru"))
        XCTAssertTrue(NukeroViewModel.isValidDomainHost("xn--e1afmkfd.xn--p1ai"))

        XCTAssertFalse(NukeroViewModel.isValidDomainHost("*.example.com"))
        XCTAssertFalse(NukeroViewModel.isValidDomainHost("foo bar.com"))
        XCTAssertFalse(NukeroViewModel.isValidDomainHost("example.com/path"))
        XCTAssertFalse(NukeroViewModel.isValidDomainHost("bad..example.com"))
        XCTAssertFalse(NukeroViewModel.isValidDomainHost(".example.com"))
        XCTAssertFalse(NukeroViewModel.isValidDomainHost("-bad.example.com"))
        XCTAssertFalse(NukeroViewModel.isValidDomainHost("203.0.113.10"))
    }

    func testStage3FormattersCountdownAndIconCache() {
        let base = Date(timeIntervalSince1970: 1_700_000_000)
        XCTAssertEqual(VGFormatters.formatCountdown(until: base.addingTimeInterval(299), now: base), "04:59")
        XCTAssertEqual(VGFormatters.formatCountdown(until: base.addingTimeInterval(1), now: base), "00:01")
        XCTAssertNil(VGFormatters.formatCountdown(until: base.addingTimeInterval(-1), now: base))

        XCTAssertTrue(AppIconCache.shared.exists("/bin/ls"))
        XCTAssertFalse(AppIconCache.shared.exists("/nonexistent/nukero-missing-binary"))
    }

    func testAuditReportDecodesFourStateAndLegacyJSON() throws {
        let newJson = """
        {
          "passed": false,
          "total": 4,
          "passedCount": 1,
          "degradedCount": 1,
          "unknownCount": 1,
          "failedCount": 1,
          "tests": [
            {"id": 1, "name": "PF", "passed": true, "status": "pass", "details": "ok"},
            {"id": 2, "name": "NetWatch", "passed": false, "status": "degraded", "details": "offline"},
            {"id": 3, "name": "TUN", "passed": false, "status": "unknown", "details": "skipped"},
            {"id": 4, "name": "Leak", "passed": false, "status": "fail", "details": "escaped"}
          ]
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(AuditReport.self, from: newJson)
        XCTAssertEqual(decoded.degradedCount, 1)
        XCTAssertEqual(decoded.unknownCount, 1)
        XCTAssertEqual(decoded.failedCount, 1)
        XCTAssertEqual(decoded.tests.map(\.status), [.pass, .degraded, .unknown, .fail])

        let legacyJson = """
        {
          "passed": false,
          "total": 2,
          "passedCount": 1,
          "failedCount": 1,
          "tests": [
            {"id": 1, "name": "PF", "passed": true, "details": "ok"},
            {"id": 2, "name": "TUN", "passed": false, "details": "bad"}
          ]
        }
        """.data(using: .utf8)!
        let legacy = try JSONDecoder().decode(AuditReport.self, from: legacyJson)
        XCTAssertEqual(legacy.tests.map(\.status), [.pass, .fail])
    }

    func testClashConnectionExplainChainFormatting() {
        let withRule = ClashConnection(
            id: "c1",
            metadata: ClashMetadata(network: "tcp", destinationIP: "1.1.1.1", destinationPort: "443", host: "claude.ai", dnsMode: "normal", processPath: "/Applications/Cursor.app/Contents/MacOS/Cursor"),
            upload: 100,
            download: 200,
            start: "2026-01-01T00:00:00Z",
            chains: ["xray-upstream"],
            rule: "DomainSuffix",
            rulePayload: "claude.ai"
        )
        XCTAssertEqual(withRule.ruleDisplay, "DomainSuffix: claude.ai")
        XCTAssertEqual(withRule.dnsDisplay, "normal")
        XCTAssertEqual(withRule.chainsDisplay, "xray-upstream")

        let finalConn = ClashConnection(
            id: "c2",
            metadata: ClashMetadata(network: "tcp", destinationIP: "8.8.8.8", destinationPort: "443", host: "example.org"),
            upload: 10,
            download: 20,
            start: "2026-01-01T00:00:00Z",
            chains: ["xray-upstream"],
            rule: "final",
            rulePayload: ""
        )
        XCTAssertEqual(finalConn.ruleDisplay, "final")
        XCTAssertEqual(finalConn.dnsDisplay, "—")
    }

    func testSakugaSpringWordsAndToggleSprites() {
        let spring = SakugaSpring(x: 0.0, k: 300, d: 20)
        spring.to = 1.0
        for _ in 0..<120 {
            spring.step(dt: 1.0 / 60.0)
        }
        XCTAssertTrue(spring.isSettled)
        XCTAssertEqual(spring.x, 1.0, accuracy: 0.01)

        for word in SakugaWord.allCases {
            let shape = SakugaWordShape.shape(for: word)
            XCTAssertGreaterThan(shape.width, 0)
            XCTAssertGreaterThan(shape.height, 0)
            XCTAssertFalse(shape.path.isEmpty)
        }

        XCTAssertEqual(SakugaToggleSprites.decodeAndDownsampleFrames().count, 43)
    }

    func testSakugaSpringHandlesLargeDtSpikeWithoutHangOrNaN() {
        let spring = SakugaSpring(x: 0.0, k: 300, d: 20)
        spring.to = 1.0

        let start = Date()
        for _ in 0..<100 {
            let value = spring.step(dt: 600.0)
            XCTAssertFalse(value.isNaN)
            XCTAssertFalse(value.isInfinite)
        }
        let elapsed = Date().timeIntervalSince(start)
        XCTAssertLessThan(elapsed, 0.25)
    }

    func testSakugaThemeWCAGContrastRatios() {
        func relativeLuminance(_ color: NSColor) -> Double {
            let srgb = color.usingColorSpace(.sRGB)!
            func lin(_ c: CGFloat) -> Double {
                let v = Double(c)
                return v <= 0.03928 ? v / 12.92 : pow((v + 0.055) / 1.055, 2.4)
            }
            return 0.2126 * lin(srgb.redComponent)
                + 0.7152 * lin(srgb.greenComponent)
                + 0.0722 * lin(srgb.blueComponent)
        }
        func contrastRatio(_ a: NSColor, _ b: NSColor) -> Double {
            let l1 = relativeLuminance(a)
            let l2 = relativeLuminance(b)
            return (max(l1, l2) + 0.05) / (min(l1, l2) + 0.05)
        }

        let lightSurfaces = [SakugaTheme.Palette.paperBgLight, SakugaTheme.Palette.cardLight]
        let lightForegrounds = [
            SakugaTheme.Palette.dimLight,
            SakugaTheme.Palette.accentPinkFill,
            VGPrimitives.Palette.emerald700,
            VGPrimitives.Palette.amber700,
            VGPrimitives.Palette.red700
        ]
        for bg in lightSurfaces {
            for fg in lightForegrounds {
                XCTAssertGreaterThanOrEqual(contrastRatio(fg, bg), 4.5)
            }
        }

        let darkCard = SakugaTheme.Palette.cardDark
        let darkForegrounds = [
            SakugaTheme.Palette.dimDark,
            SakugaTheme.Palette.accentPink,
            VGPrimitives.Palette.emerald400,
            VGPrimitives.Palette.amber400,
            VGPrimitives.Palette.red400
        ]
        for fg in darkForegrounds {
            XCTAssertGreaterThanOrEqual(contrastRatio(fg, darkCard), 4.5)
        }
    }

    @MainActor
    func testSakugaFXEnginePopoverSafePointKeepsToggleCentered() {
        let engine = SakugaFXEngine(isPopover: true)
        engine.updateStageSize(CGSize(width: VGComponentTokens.Popover.width, height: 180))

        // SakugaToggle sits at x ≈ 198 inside the 316 pt popover (with gear + ellipsis on its right)
        let toggleCenter = CGPoint(x: 198, y: 42)
        let resolved = engine.safePoint(toggleCenter)
        XCTAssertEqual(resolved.x, toggleCenter.x, accuracy: 0.1)

        // Near right edge, safePoint clamps within [44, 316 - 44]
        let nearEdge = engine.safePoint(CGPoint(x: 308, y: 42))
        XCTAssertLessThanOrEqual(nearEdge.x, VGComponentTokens.Popover.width - 44)
    }

    @MainActor
    func testUpdaterAndSakugaEngineInvalidateOnlyTheirReaders() {
        let updater = GitHubReleaseUpdater.shared
        let savedError = updater.backendInstallError
        defer { updater.backendInstallError = savedError }
        let errorReaderInvalidated = LockedValue<Bool>(false)
        let statusReaderInvalidated = LockedValue<Bool>(false)
        withObservationTracking { _ = updater.backendInstallError } onChange: { errorReaderInvalidated.value = true }
        withObservationTracking { _ = updater.status } onChange: { statusReaderInvalidated.value = true }
        updater.backendInstallError = "test"
        XCTAssertTrue(errorReaderInvalidated.value)
        XCTAssertFalse(statusReaderInvalidated.value)

        // Per-frame engine bookkeeping is @ObservationIgnored: only hasActiveEffects may redraw the canvas.
        let engine = SakugaFXEngine(isPopover: false)
        let canvasInvalidated = LockedValue<Bool>(false)
        withObservationTracking { _ = engine.hasActiveEffects } onChange: { canvasInvalidated.value = true }
        engine.updateStageSize(CGSize(width: 400, height: 300))
        engine.isCalm = true
        XCTAssertFalse(canvasInvalidated.value)
    }

    func testIndeterminateProgressSweepIsSmoothAndOneWay() {
        let period = SakugaProgress.sweepPeriod
        let seg = SakugaProgress.segmentFraction
        let base = 1_000.0 * period
        XCTAssertEqual(SakugaProgress.sweepLeadingEdge(at: base), -seg, accuracy: 1e-9)
        XCTAssertEqual(SakugaProgress.sweepLeadingEdge(at: base + period * 0.999_999), 1.0, accuracy: 1e-4)
        // 120 Hz frames: never moves backwards within a sweep, and no frame jumps more than 3% of the track.
        var previous = SakugaProgress.sweepLeadingEdge(at: base)
        for frame in 1..<Int(period * 120) {
            let x = SakugaProgress.sweepLeadingEdge(at: base + Double(frame) / 120.0)
            XCTAssertGreaterThanOrEqual(x, previous - 1e-12)
            XCTAssertLessThan(x - previous, 0.03)
            previous = x
        }
    }

    func testDownloadProgressIsThrottledMonotonicAndAlwaysReachesComplete() {
        let throttle = DownloadProgressThrottle()
        let total: Int64 = 41_000_000
        var reported: [Double] = []
        var written: Int64 = 0
        while written < total {
            written = min(total, written + 16_384)
            if let f = throttle.fraction(written: written, expected: total) { reported.append(f) }
        }
        XCTAssertLessThanOrEqual(reported.count, Int(1 / DownloadProgressThrottle.minimumStep) + 1)
        XCTAssertEqual(reported, reported.sorted())
        XCTAssertEqual(reported.last, 1.0)
        XCTAssertNil(throttle.fraction(written: total, expected: total))
        XCTAssertNil(throttle.fraction(written: 10, expected: 0))
    }

    func testResumableDownloaderStallDetection() {
        let t0 = Date(timeIntervalSince1970: 1_000)
        XCTAssertFalse(ResumableDownloader.isStalled(lastActivity: t0, now: t0.addingTimeInterval(14.9), timeout: 15))
        XCTAssertTrue(ResumableDownloader.isStalled(lastActivity: t0, now: t0.addingTimeInterval(15.1), timeout: 15))
        // The default policy restarts a silent attempt well before URLSession's own 60 s idle timeout.
        XCTAssertLessThan(ResumableDownloader.Policy().stallTimeout, 60)
        XCTAssertGreaterThan(ResumableDownloader.Policy().maxAttempts, 1)
    }

    func testResumableDownloaderRetriesOnlyTransientNetworkErrors() {
        XCTAssertTrue(ResumableDownloader.isRetryable(URLError(.timedOut)))
        XCTAssertTrue(ResumableDownloader.isRetryable(URLError(.networkConnectionLost)))
        XCTAssertFalse(ResumableDownloader.isRetryable(URLError(.cancelled)))
        XCTAssertFalse(ResumableDownloader.isRetryable(URLError(.badServerResponse)))
        XCTAssertFalse(ResumableDownloader.isRetryable(CancellationError()))
    }

    /// A local server freezes the first response mid-body (connection open, no bytes) — what a frozen
    /// tunnel flow looks like. The downloader must detect the stall and finish via a Range request.
    func testResumableDownloaderResumesAfterMidBodyStall() async throws {
        let python = "/usr/bin/python3"
        guard FileManager.default.isExecutableFile(atPath: python) else { throw XCTSkip("python3 not available") }
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("vg-resume-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }
        let server = dir.appendingPathComponent("server.py")
        try Self.stallingServerScript.write(to: server, atomically: true, encoding: .utf8)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: python)
        process.arguments = ["-I", server.path]
        let out = Pipe()
        process.standardOutput = out
        try process.run()
        defer { process.terminate() }
        guard let portLine = String(data: out.fileHandleForReading.availableData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
              let port = Int(portLine) else {
            return XCTFail("server did not report its port")
        }

        let lock = NSLock()
        var retries: [Int] = []
        let downloader = ResumableDownloader(
            policy: .init(stallTimeout: 1.5, maxAttempts: 3, totalTimeout: 60, checkInterval: 0.25),
            onProgress: { _ in },
            onRetry: { attempt, _ in lock.lock(); retries.append(attempt); lock.unlock() }
        )
        let started = Date()
        let (file, response) = try await downloader.download(from: URL(string: "http://127.0.0.1:\(port)/blob")!)
        defer { try? FileManager.default.removeItem(at: file) }
        // The frozen response stays open for 30 s: finishing quickly proves the watchdog, not a reset, resumed it.
        XCTAssertLessThan(Date().timeIntervalSince(started), 10)
        let data = try Data(contentsOf: file)
        XCTAssertEqual(response.statusCode, 206, "second attempt must resume with Range, not restart")
        XCTAssertEqual(data.count, Self.stallBlobSize)
        XCTAssertEqual(data, Data((0..<Self.stallBlobSize).map { UInt8($0 % 251) }))
        let recordedRetries = lock.withLock { retries }
        XCTAssertEqual(recordedRetries, [2])
    }

    private static let stallBlobSize = 4 * 1024 * 1024

    private static let stallingServerScript = """
    import http.server, socketserver, sys, threading, time
    SIZE = 4 * 1024 * 1024
    BLOB = bytes(i % 251 for i in range(SIZE))
    state = {"first": True}
    class H(http.server.BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"
        def log_message(self, *a): pass
        def do_GET(self):
            rng = self.headers.get("Range")
            start = int(rng.split("=")[1].split("-")[0]) if rng else 0
            body = BLOB[start:]
            self.send_response(206 if rng else 200)
            self.send_header("Accept-Ranges", "bytes")
            self.send_header("ETag", '"vg-test"')
            self.send_header("Last-Modified", "Sat, 12 Dec 2026 10:00:00 GMT")
            self.send_header("Content-Type", "application/octet-stream")
            self.send_header("Content-Length", str(len(body)))
            if rng:
                self.send_header("Content-Range", "bytes %d-%d/%d" % (start, SIZE - 1, SIZE))
            self.end_headers()
            if state["first"]:
                state["first"] = False
                self.wfile.write(body[:1024 * 1024]); self.wfile.flush()
                time.sleep(30)  # frozen flow: connection stays open, no bytes
                return
            self.wfile.write(body)
    class S(socketserver.ThreadingMixIn, http.server.HTTPServer):
        daemon_threads = True
    srv = S(("127.0.0.1", 0), H)
    print(srv.server_address[1], flush=True)
    threading.Thread(target=srv.serve_forever, daemon=True).start()
    time.sleep(120)
    """

    func testSystemStatusDecodesNetwatchActivePresentAndAbsent() throws {
        // Must use standard JSONDecoder() (.useDefaultKeys) identical to NukeroService
        let decoder = JSONDecoder()

        let basePayload = """
        {
          "isProtectionOn": true,
          "pfActive": true,
          "utunActive": true,
          "coresAlive": true,
          "pfEnabled": true,
          "pfRulesCount": 12,
          "pfBlockedPackets": 0,
          "xrayRunning": {"running": true, "pid": 100, "gid": "889", "user": "_nukero_proxy"},
          "singboxRunning": {"running": true, "pid": 101, "gid": 890, "user": "root"},
          "utunInterface": "utun99"
        """

        let withTrue = (basePayload + ", \"netwatchActive\": true, \"captivePauseActive\": false }").data(using: .utf8)!
        let decodedTrue = try decoder.decode(SystemStatus.self, from: withTrue)
        XCTAssertEqual(decodedTrue.netwatchActive, true)
        XCTAssertEqual(decodedTrue.captivePauseActive, false)
        XCTAssertEqual(decodedTrue.pfActive, true)
        XCTAssertEqual(decodedTrue.utunActive, true)
        XCTAssertEqual(decodedTrue.coresAlive, true)

        let withFalse = (basePayload + ", \"netwatchActive\": false, \"captivePauseActive\": true }").data(using: .utf8)!
        let decodedFalse = try decoder.decode(SystemStatus.self, from: withFalse)
        XCTAssertEqual(decodedFalse.netwatchActive, false)
        XCTAssertEqual(decodedFalse.captivePauseActive, true)

        let withoutField = (basePayload + " }").data(using: .utf8)!
        let decodedAbsent = try decoder.decode(SystemStatus.self, from: withoutField)
        XCTAssertNil(decodedAbsent.netwatchActive)
        XCTAssertNil(decodedAbsent.captivePauseActive)

        // Transitional CLI/App skew fallback: legacy snake_case keys decode cleanly too
        let legacySkew = """
        {
          "isProtectionOn": false,
          "pf_active": true,
          "utun_active": false,
          "cores_alive": false,
          "netwatch_active": true,
          "captive_pause_active": true,
          "pfEnabled": true,
          "pfRulesCount": 5,
          "pfBlockedPackets": 0,
          "xrayRunning": {"running": false, "pid": null, "gid": null, "user": null},
          "singboxRunning": {"running": false, "pid": null, "gid": null, "user": null},
          "utunInterface": null
        }
        """.data(using: .utf8)!
        let decodedSkew = try decoder.decode(SystemStatus.self, from: legacySkew)
        XCTAssertEqual(decodedSkew.netwatchActive, true)
        XCTAssertEqual(decodedSkew.captivePauseActive, true)
        XCTAssertEqual(decodedSkew.pfActive, true)
        XCTAssertEqual(decodedSkew.utunActive, false)
        XCTAssertEqual(decodedSkew.coresAlive, false)
    }

    @MainActor
    func testTrafficAggregatorFiltersSearchesGroupsAndSorts() {
        let c1 = ClashConnection(
            id: "1",
            metadata: ClashMetadata(network: "tcp", destinationIP: "203.0.113.10", destinationPort: "443", host: "api.example.com", dnsMode: "normal", processPath: "/Applications/Google Chrome.app/Contents/Frameworks/Helper.app/Contents/MacOS/Helper"),
            upload: 100,
            download: 400,
            start: "2026-01-01T00:00:00Z",
            chains: ["xray-upstream"],
            rule: "DomainSuffix",
            rulePayload: "example.com"
        )
        let c2 = ClashConnection(
            id: "2",
            metadata: ClashMetadata(network: "tcp", destinationIP: "203.0.113.10", destinationPort: "443", host: "api.example.com", dnsMode: "normal", processPath: "/Applications/Google Chrome.app/Contents/MacOS/Google Chrome"),
            upload: 50,
            download: 150,
            start: "2026-01-01T00:00:01Z",
            chains: ["xray-upstream"],
            rule: "DomainSuffix",
            rulePayload: "example.com"
        )
        let c3 = ClashConnection(
            id: "3",
            metadata: ClashMetadata(network: "tcp", destinationIP: "198.51.100.20", destinationPort: "8443", host: "mail.ru", dnsMode: "normal", processPath: "/Applications/Mail.app/Contents/MacOS/Mail"),
            upload: 300,
            download: 700,
            start: "2026-01-01T00:00:02Z",
            chains: ["direct"],
            rule: "DomainSuffix",
            rulePayload: "ru"
        )

        let allRes = TrafficAggregator.aggregate(connections: [c1, c2, c3], filter: .all, searchQuery: "")
        XCTAssertEqual(allRes.filtered.count, 3)
        XCTAssertEqual(allRes.grouped.count, 2)
        // c3 has 1000 bytes, c1+c2 has 700 bytes -> c3 sorted first
        XCTAssertEqual(allRes.grouped[0].destinationHost, "mail.ru")
        XCTAssertEqual(allRes.grouped[0].totalDownload, 700)
        XCTAssertEqual(allRes.grouped[1].destinationHost, "api.example.com")
        XCTAssertEqual(allRes.grouped[1].connectionCount, 2)
        XCTAssertEqual(allRes.grouped[1].totalDownload, 550)
        XCTAssertEqual(allRes.grouped[1].totalUpload, 150)

        let proxyRes = TrafficAggregator.aggregate(connections: [c1, c2, c3], filter: .proxy, searchQuery: "")
        XCTAssertEqual(proxyRes.filtered.map(\.id), ["1", "2"])

        let directRes = TrafficAggregator.aggregate(connections: [c1, c2, c3], filter: .direct, searchQuery: "")
        XCTAssertEqual(directRes.filtered.map(\.id), ["3"])

        let portSearch = TrafficAggregator.aggregate(connections: [c1, c2, c3], filter: .all, searchQuery: "8443")
        XCTAssertEqual(portSearch.filtered.map(\.id), ["3"])

        let ipSearch = TrafficAggregator.aggregate(connections: [c1, c2, c3], filter: .all, searchQuery: "203.0.113.10")
        XCTAssertEqual(ipSearch.filtered.map(\.id), ["1", "2"])
    }

    @MainActor
    func testDomainControllersStateAndObjectWillChangeForwarding() {
        var toasts: [(String, Bool)] = []
        let store = RulesStore(
            onToast: { msg, isErr in toasts.append((msg, isErr)) },
            onRefreshStatus: {}
        )
        store.addDomain(input: "https://WWW.Claude.AI/chat", action: .proxy)
        XCTAssertEqual(store.rules.domains.count, 1)
        XCTAssertEqual(store.rules.domains[0].domain, "claude.ai")
        XCTAssertTrue(store.hasUnappliedChanges)

        // Duplicate domain is rejected with error toast
        store.addDomain(input: "claude.ai", action: .direct)
        XCTAssertEqual(store.rules.domains.count, 1)
        XCTAssertEqual(toasts.last?.1, true)

        // Discard restores lastAppliedRules
        store.discardChanges()
        XCTAssertTrue(store.rules.domains.isEmpty)
        XCTAssertFalse(store.hasUnappliedChanges)

        // DiagnosticsController markdown generation
        let diag = DiagnosticsController(
            onToast: { _, _ in },
            onNeedStateSnapshot: {
                DiagnosticsController.StateSnapshot(
                    isProtectionActive: true,
                    status: .initial,
                    activeServerName: "TestNode"
                )
            }
        )
        let md = diag.buildSupportReport()
        XCTAssertTrue(md.contains("# Nukero Support Report"))
        XCTAssertTrue(md.contains("- **Protection Active:** true"))
        XCTAssertFalse(md.contains("TestNode"), "the support report never names the active server")

        // PauseSessionController countdown formatting
        let pauseCtrl = PauseSessionController(
            onToast: { _, _ in },
            onAdvanceEpoch: { 1 },
            onCurrentEpoch: { 1 },
            onIsTogglingPower: { false },
            onIsProtectionActive: { false },
            onRefreshStatus: { _, _ in },
            onWakeSettled: {}
        )
        pauseCtrl.setPauseEndDate(Date().addingTimeInterval(120))
        XCTAssertTrue(pauseCtrl.isPauseActive)
        XCTAssertNotNil(pauseCtrl.menuBarPauseText)
        pauseCtrl.setPauseEndDate(nil)
        XCTAssertFalse(pauseCtrl.isPauseActive)

        // Observation tracks forwarded child state granularly: a rules edit must invalidate
        // readers of `vm.rules` but not readers of unrelated state such as `vm.servers`.
        let vm = NukeroViewModel(service: .shared, startBackgroundTasks: false)
        let rulesReaderInvalidated = LockedValue<Bool>(false)
        let serversReaderInvalidated = LockedValue<Bool>(false)
        withObservationTracking { _ = vm.rules } onChange: { rulesReaderInvalidated.value = true }
        withObservationTracking { _ = vm.servers } onChange: { serversReaderInvalidated.value = true }
        vm.rulesStore.addDomain(input: "openai.com", action: .proxy)
        XCTAssertTrue(rulesReaderInvalidated.value)
        XCTAssertFalse(serversReaderInvalidated.value)
    }

    func testPresetsDecodeLegacyRulesWithoutUdpProxy() throws {
        let legacy = #"{"aiServicesProxy": true, "ruDirect": false, "blockQuic": true}"#
        let presets = try JSONDecoder().decode(PresetsConfig.self, from: Data(legacy.utf8))
        XCTAssertFalse(presets.ruDirect)
        XCTAssertTrue(presets.udpProxy, "rules.json from older versions must default to UDP via tunnel")

        var off = presets
        off.udpProxy = false
        let roundTrip = try JSONDecoder().decode(PresetsConfig.self, from: JSONEncoder().encode(off))
        XCTAssertEqual(roundTrip, off)
    }

    func testOnboardingPolicySkipsUpgradingUsersAndCompletedState() {
        XCTAssertFalse(OnboardingPolicy.shouldShow(completed: true, backendInstalled: false, serversEmpty: true))
        XCTAssertFalse(OnboardingPolicy.shouldShow(completed: false, backendInstalled: true, serversEmpty: false))
        XCTAssertTrue(OnboardingPolicy.shouldShow(completed: false, backendInstalled: false, serversEmpty: true))
        XCTAssertTrue(OnboardingPolicy.shouldShow(completed: false, backendInstalled: true, serversEmpty: true))
    }

    func testDiagnosticsSupportReportMasksAllSecretsAndServerAddresses() throws {
        let statusJSON = """
        {
          "isProtectionOn": true,
          "pfEnabled": true,
          "pfRulesCount": 24,
          "pfBlockedPackets": 7,
          "xrayRunning": {"running": true, "pid": 111},
          "singboxRunning": {"running": true, "pid": 222},
          "utunInterface": "utun99",
          "clashApiSecret": "super-secret-clash-token-9876543210",
          "activeServerName": "SecretProdNode",
          "relayIp": "203.0.113.42"
        }
        """
        let status = try JSONDecoder().decode(SystemStatus.self, from: Data(statusJSON.utf8))
        let srv1 = ServerProfile(
            id: "11111111-1111-4111-8111-111111111111",
            name: "SecretProdNode",
            protocol: "vless",
            host: "relay.example.com",
            port: 443,
            transport: "tcp",
            security: "reality",
            sni: "sni.example.com"
        )
        let srv2 = ServerProfile(
            id: "22222222-2222-4222-8222-222222222222",
            name: "BackupWG",
            protocol: "amneziawg",
            host: "203.0.113.99",
            port: 51820,
            transport: "udp",
            security: "amneziawg"
        )
        let logsJSON = """
        {
          "generatedAt": "2026-12-14T12:00:00Z",
          "logs": {
            "singbox": "connect SecretProdNode /Users/testOwner/Desktop SNI.EXAMPLE.COM relay.example.com 203.0.113.42 secret=super-secret-clash-token-9876543210",
            "xray": "link vless://aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee@relay.example.com:443?pbk=REALITYKEY",
            "awg": "PrivateKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=\\nvpn://0000ABCD1234",
            "pf": "sub https://panel.example.com/sub/my-private-sub-token-xyz",
            "netwatch": "SSID: HomeWiFi5G\\ninet 192.168.1.45"
          },
          "system": {
            "pfRules": "pass out to 203.0.113.42",
            "dns": "nameserver[0] : 192.168.1.1",
            "utun": "inet 172.19.0.1 --> 172.19.0.2"
          }
        }
        """
        let logs = try JSONDecoder().decode(DiagnosticsLogsSnapshot.self, from: Data(logsJSON.utf8))

        let report = DiagnosticsSupportReport.build(.init(
            appVersion: "4.1.0",
            macOSVersion: "Version 15.0",
            architecture: "arm64",
            transportKind: "sudoCLI",
            generatedAt: "2026-12-14T12:00:00Z",
            isProtectionActive: true,
            status: status,
            servers: [srv1, srv2],
            auditReport: nil,
            logsSnapshot: logs
        ))

        for forbidden in [
            "super-secret-clash-token-9876543210",
            "relay.example.com",
            "203.0.113.42",
            "203.0.113.99",
            "SecretProdNode",
            "aaaaaaaa-bbbb-4ccc-8ddd-eeeeeeeeeeee",
            "AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=",
            "0000ABCD1234",
            "my-private-sub-token-xyz",
            "HomeWiFi5G",
            "192.168.1.45", "testOwner", "SNI.EXAMPLE.COM", "192.168.1.1", "172.19.0.2",
        ] {
            XCTAssertFalse(report.contains(forbidden), "Support report leaked sensitive value: \(forbidden)")
        }
        XCTAssertTrue(report.contains("<server-1>"))
        XCTAssertTrue(report.contains("Configured Servers:** 2 (amneziawg=1, vless=1)"))
        XCTAssertTrue(report.contains("inet <local-ip>"))
        XCTAssertTrue(report.contains("<redacted-ssid>"))
    }

    func testSupportReportExportsAuditStatusesNotDetails() throws {
        let status = try JSONDecoder().decode(SystemStatus.self, from: Data(#"{"isProtectionOn":true,"pfEnabled":true,"pfRulesCount":1,"pfBlockedPackets":0,"xrayRunning":{"running":true,"pid":1},"singboxRunning":{"running":true,"pid":2},"utunInterface":"utun99"}"#.utf8))
        let items = [
            AuditTestItem(id: 11, name: "11. Egress", passed: false, status: .unknown,
                          details: "Exit 203.0.113.7 / 2001:db8::7 observed"),
            AuditTestItem(id: 6, name: "6. Direct IPv4", passed: true, status: .pass, details: "BLOCKED 198.51.100.9"),
        ]
        let audit = AuditReport(passed: false, total: 2, passedCount: 1, degradedCount: 0, unknownCount: 1, failedCount: 0, tests: items)
        let report = DiagnosticsSupportReport.build(.init(
            appVersion: "1", macOSVersion: "15", architecture: "arm64", transportKind: "sudoCLI",
            generatedAt: "2026-12-14T12:00:00Z", isProtectionActive: true, status: status,
            servers: [], auditReport: audit, logsSnapshot: nil
        ))
        for forbidden in ["203.0.113.7", "2001:db8::7", "198.51.100.9", "observed"] {
            XCTAssertFalse(report.contains(forbidden), forbidden)
        }
        XCTAssertTrue(report.contains("UNKNOWN"))
        XCTAssertTrue(report.contains("PASS"))
    }

    func testUserFacingReleaseNotesStripsBoilerplateAndGeneratedTail() {
        let body = """
        ### Добавлено
        - Поддержка **установки в 1 команду**.
        - Лендинг на GitHub Pages.

        ### Установка (macOS 14+, Apple Silicon)
        1. Скачайте архив.

        ### Встроенные компоненты
        sing-box 1.14.4

        ## What's Changed
        * fix by @dev

        **Full Changelog**: https://github.com/KoraVex/nukero/compare/v4.0.0...v4.0.1
        """
        let extracted = GitHubReleaseInfo.extractUserFacingReleaseNotes(from: body)
        XCTAssertEqual(
            extracted,
            "### Добавлено\n- Поддержка **установки в 1 команду**.\n- Лендинг на GitHub Pages."
        )

        let generatedOnly = """
        ## What's Changed
        * chore: bump

        **Full Changelog**: https://example.com
        """
        XCTAssertNil(GitHubReleaseInfo.extractUserFacingReleaseNotes(from: generatedOnly))

        let longBody = String(repeating: "a", count: 2500)
        let truncated = GitHubReleaseInfo.extractUserFacingReleaseNotes(from: longBody, maxLength: 100)
        XCTAssertNotNil(truncated)
        XCTAssertLessThanOrEqual(truncated!.count, 100)
        XCTAssertTrue(truncated!.hasSuffix("…"))
    }

    func testReleaseAssetSelectionIsArchitectureExact() {
        let arm = GitHubReleaseInfo.zipAssetName(arch: "arm64")
        XCTAssertEqual(arm, "Nukero-macos-arm64.zip")
        func asset(_ name: String) -> GitHubReleaseAsset {
            GitHubReleaseAsset(name: name, browserDownloadUrl: "https://example.com/\(name)", size: 1)
        }
        let foreignOnly = GitHubReleaseInfo(
            tagName: "v9.0.0", name: nil, body: nil, htmlUrl: "https://example.com", publishedAt: nil,
            assets: [asset("Nukero-macos-x86_64-other.zip"), asset("Nukero-macos-x86_64-other.zip.sig"), asset("notes.sha256")]
        )
        XCTAssertNil(foreignOnly.zipAsset, "a build for another architecture must never be picked")
        XCTAssertNil(foreignOnly.sigAsset)
        XCTAssertNil(foreignOnly.sha256Asset)

        let native = GitHubReleaseInfo.zipAssetName()
        let matching = GitHubReleaseInfo(
            tagName: "v9.0.0", name: nil, body: nil, htmlUrl: "https://example.com", publishedAt: nil,
            assets: [asset(native), asset(native + ".sha256"), asset(native + ".sig")]
        )
        XCTAssertEqual(matching.zipAsset?.name, native)
        XCTAssertEqual(matching.sigAsset?.name, native + ".sig")
        XCTAssertEqual(matching.sha256Asset?.name, native + ".sha256")
    }

    /// A bundle replaced under the running process (update.sh, manual copy) must never be offered
    /// an older GitHub release: the stale process would otherwise roll the newer bundle back.
    func testReleaseStatusNeverOffersRollbackOverNewerBundleOnDisk() {
        let native = GitHubReleaseInfo.zipAssetName()
        func release(_ tag: String) -> GitHubReleaseInfo {
            GitHubReleaseInfo(
                tagName: tag, name: nil, body: nil, htmlUrl: "https://example.com", publishedAt: nil,
                assets: [native, native + ".sha256", native + ".sig"].map {
                    GitHubReleaseAsset(name: $0, browserDownloadUrl: "https://example.com/\($0)", size: 1)
                }
            )
        }
        // Stale process 3.1.0, bundle on disk 3.2.0, GitHub latest 3.1.1: restart, never "update".
        XCTAssertEqual(
            GitHubReleaseUpdater.resolveStatus(release: release("v3.1.1"), running: "3.1.0", installed: "3.2.0"),
            .restartRequired(runningVersion: "3.1.0", installedVersion: "3.2.0")
        )
        // Even a release newer than both waits for the restart.
        XCTAssertEqual(
            GitHubReleaseUpdater.resolveStatus(release: release("v3.3.0"), running: "3.1.0", installed: "3.2.0"),
            .restartRequired(runningVersion: "3.1.0", installedVersion: "3.2.0")
        )
        XCTAssertEqual(
            GitHubReleaseUpdater.resolveStatus(release: release("v3.2.1"), running: "3.2.0", installed: "3.2.0"),
            .updateAvailable(release("v3.2.1"))
        )
        XCTAssertEqual(
            GitHubReleaseUpdater.resolveStatus(release: release("v3.1.1"), running: "3.2.0", installed: "3.2.0"),
            .upToDate(currentVersion: "3.2.0", latestVersion: "3.1.1")
        )
        XCTAssertEqual(GitHubReleaseUpdater.baselineVersion(running: "3.1.0", installed: "3.2.0"), "3.2.0")
        XCTAssertEqual(GitHubReleaseUpdater.baselineVersion(running: "3.2.0", installed: "3.1.0"), "3.2.0")
        XCTAssertNotNil(
            GitHubReleaseUpdater.rejectReasonForStagedVersion(
                "3.1.1", advertised: "3.1.1",
                current: GitHubReleaseUpdater.baselineVersion(running: "3.1.0", installed: "3.2.0")
            ),
            "the staged-archive guard must compare against the bundle on disk, not the stale process"
        )
    }

    func testStagedReleaseVersionGuardRejectsMismatchAndRollback() {
        XCTAssertNil(GitHubReleaseUpdater.rejectReasonForStagedVersion("3.1.0", advertised: "3.1.0", current: "3.0.1"))
        XCTAssertNotNil(GitHubReleaseUpdater.rejectReasonForStagedVersion(nil, advertised: "3.1.0", current: "3.0.1"))
        XCTAssertNotNil(GitHubReleaseUpdater.rejectReasonForStagedVersion("3.0.0", advertised: "3.1.0", current: "3.0.1"),
                        "an older signed archive served under a newer tag must be rejected")
        XCTAssertNotNil(GitHubReleaseUpdater.rejectReasonForStagedVersion("3.0.1", advertised: "3.0.1", current: "3.0.1"))
        XCTAssertNotNil(GitHubReleaseUpdater.rejectReasonForStagedVersion("3.1.0-beta.1", advertised: "3.1.0-beta.1", current: "3.1.0"))
    }

    func testBackendInstallFailureMessages() {
        XCTAssertTrue(GitHubReleaseUpdater.describeInstallFailure(status: 1, stderr: "execution error: User canceled. (-128)")
            .contains("отменена"))
        let failed = GitHubReleaseUpdater.describeInstallFailure(
            status: 1,
            stderr: "\u{1B}[31m[!] Error: Unsupported sing-box version\u{1B}[0m\n\n"
        )
        XCTAssertTrue(failed.hasSuffix("[!] Error: Unsupported sing-box version"), failed)
        XCTAssertTrue(GitHubReleaseUpdater.describeInstallFailure(status: 7, stderr: "").contains("код 7"))
    }

    func testTunnelTransitionNoticeOnlyForArmedDropAndRecovery() {
        XCTAssertEqual(TunnelTransitionNotice.event(from: .on(exitIP: .idle), to: .tunnelRecovering), .dropped)
        XCTAssertEqual(TunnelTransitionNotice.event(from: .tunnelRecovering, to: .on(exitIP: .loading)), .recovered)
        // Deliberate user transitions and exit-IP refreshes must stay silent.
        XCTAssertNil(TunnelTransitionNotice.event(from: .on(exitIP: .idle), to: .turningOff))
        XCTAssertNil(TunnelTransitionNotice.event(from: .turningOn, to: .on(exitIP: .idle)))
        XCTAssertNil(TunnelTransitionNotice.event(from: .on(exitIP: .loading), to: .on(exitIP: .resolved("203.0.113.7"))))
        XCTAssertNil(TunnelTransitionNotice.event(from: .tunnelRecovering, to: .off))
    }

    func testMenuBarPopoverGeometryShrinksWithPinnedTop() {
        let visible = NSRect(x: 0, y: 0, width: 1440, height: 875)
        let expandedFrame = NSRect(x: 900, y: 551, width: 316, height: 320)
        // Shrinking from 320pt down to 155pt must keep maxY anchored at 871 (875 - 4)
        let shrunk = MenuBarPopoverGeometry.anchoredFrame(
            currentFrame: expandedFrame,
            targetFrameSize: NSSize(width: 316, height: 155),
            anchorMaxY: 871,
            visibleFrame: visible
        )
        XCTAssertEqual(shrunk.origin.x, 900)
        XCTAssertEqual(shrunk.width, 316)
        XCTAssertEqual(shrunk.height, 155)
        XCTAssertEqual(shrunk.maxY, 871)
        XCTAssertEqual(shrunk.origin.y, 716)

        // Clamps to visible.minY if target height exceeds available vertical space
        let clamped = MenuBarPopoverGeometry.anchoredFrame(
            currentFrame: expandedFrame,
            targetFrameSize: NSSize(width: 316, height: 1000),
            anchorMaxY: 871,
            visibleFrame: visible
        )
        XCTAssertEqual(clamped.origin.y, 0)
        XCTAssertEqual(clamped.height, 1000)

        // Measured SwiftUI size must override stale larger AppKit fittingSize and lock width
        let resolvedFromMeasured = MenuBarPopoverGeometry.resolvedContentSize(
            measured: CGSize(width: 340, height: 154.2),
            fitting: CGSize(width: 360, height: 320),
            fixedWidth: VGComponentTokens.Popover.width
        )
        XCTAssertEqual(resolvedFromMeasured, NSSize(width: VGComponentTokens.Popover.width, height: 155))

        // Falls back to fittingSize with fixedWidth when measured size is not yet populated
        let resolvedFromFitting = MenuBarPopoverGeometry.resolvedContentSize(
            measured: .zero,
            fitting: CGSize(width: 350, height: 180.4),
            fixedWidth: VGComponentTokens.Popover.width
        )
        XCTAssertEqual(resolvedFromFitting, NSSize(width: VGComponentTokens.Popover.width, height: 181))
    }

    func testLanAllowValidatorAndStatusDecoding() throws {
        XCTAssertTrue(LanAllowValidator.isValidRFC1918HostIP("10.0.0.1"))
        XCTAssertTrue(LanAllowValidator.isValidRFC1918HostIP("172.16.0.5"))
        XCTAssertTrue(LanAllowValidator.isValidRFC1918HostIP("172.31.255.254"))
        XCTAssertTrue(LanAllowValidator.isValidRFC1918HostIP("192.168.1.1"))

        XCTAssertFalse(LanAllowValidator.isValidRFC1918HostIP("8.8.8.8"))
        XCTAssertFalse(LanAllowValidator.isValidRFC1918HostIP("127.0.0.1"))
        XCTAssertFalse(LanAllowValidator.isValidRFC1918HostIP("169.254.1.1"))
        XCTAssertFalse(LanAllowValidator.isValidRFC1918HostIP("172.32.0.1"))
        XCTAssertFalse(LanAllowValidator.isValidRFC1918HostIP("192.168.1.0/24"))
        XCTAssertFalse(LanAllowValidator.isValidRFC1918HostIP("google.com"))

        let json = """
        {
          "enabled": true,
          "hosts": [
            {"ip": "192.168.1.1", "label": "Роутер"},
            {"ip": "192.168.1.50", "label": "ТВ"}
          ],
          "activePfIps": ["192.168.1.1", "192.168.1.50"],
          "default_gateway": "192.168.1.1"
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(LanAllowStatus.self, from: json)
        XCTAssertTrue(decoded.enabled)
        XCTAssertEqual(decoded.hosts.count, 2)
        XCTAssertEqual(decoded.defaultGateway, "192.168.1.1")
        XCTAssertEqual(decoded.activePfIps, ["192.168.1.1", "192.168.1.50"])
    }

    func testLanDiscoverResponseDecodesDevices() throws {
        let json = """
        {
          "interface": "en0",
          "subnet": "192.168.1.0/24",
          "devices": [
            {
              "ip": "192.168.1.1",
              "mac": "50:ff:20:ab:b8:90",
              "hostname": null,
              "vendor": "Keenetic",
              "services": ["Web", "SSH"],
              "suggested_label": "Роутер (Keenetic)",
              "is_gateway": true
            },
            {
              "ip": "192.168.1.50",
              "mac": "24:0a:c4:11:22:33",
              "hostname": "esp32-lamp",
              "vendor": "Espressif",
              "services": ["ADB"],
              "suggested_label": "esp32-lamp (ADB)",
              "is_gateway": false
            }
          ]
        }
        """.data(using: .utf8)!
        let decoded = try JSONDecoder().decode(LanDiscoverResponse.self, from: json)
        XCTAssertEqual(decoded.interface, "en0")
        XCTAssertEqual(decoded.subnet, "192.168.1.0/24")
        XCTAssertEqual(decoded.devices.count, 2)
        XCTAssertTrue(decoded.devices[0].isGateway)
        XCTAssertEqual(decoded.devices[0].suggestedLabel, "Роутер (Keenetic)")
        XCTAssertEqual(decoded.devices[1].hostname, "esp32-lamp")
        XCTAssertEqual(decoded.devices[1].services, ["ADB"])
    }

    func testMenuBarShieldIconStatesAndRetinaRendering() throws {
        let disconnected = MenuBarShieldIcon.render(state: .disconnected)
        XCTAssertEqual(disconnected.size, NSSize(width: 18, height: 18))
        XCTAssertTrue(disconnected.isTemplate)

        let connected = MenuBarShieldIcon.render(state: .connected)
        XCTAssertEqual(connected.size, NSSize(width: 18, height: 18))
        XCTAssertFalse(connected.isTemplate)

        let connecting0 = MenuBarShieldIcon.render(state: .connecting(frame: 0))
        let connecting1 = MenuBarShieldIcon.render(state: .connecting(frame: 1))
        let connecting2 = MenuBarShieldIcon.render(state: .connecting(frame: 2))
        XCTAssertEqual(connecting0.size, NSSize(width: 18, height: 18))
        XCTAssertTrue(connecting0.isTemplate)
        XCTAssertTrue(connecting1.isTemplate)
        XCTAssertTrue(connecting2.isTemplate)

        let error = MenuBarShieldIcon.render(state: .error)
        XCTAssertEqual(error.size, NSSize(width: 18, height: 18))
        XCTAssertFalse(error.isTemplate)

        // Render into a 2x Retina bitmap context (36x36 px) to verify crisp backing output,
        // color accuracy, and negative-space diagonal cut transparency.
        func renderRetinaRGBA(_ image: NSImage) -> [UInt8] {
            let width = 36
            let height = 36
            var pixels = [UInt8](repeating: 0, count: width * height * 4)
            let colorSpace = CGColorSpace(name: CGColorSpace.sRGB)!
            let ctx = CGContext(
                data: &pixels,
                width: width,
                height: height,
                bitsPerComponent: 8,
                bytesPerRow: width * 4,
                space: colorSpace,
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )!
            ctx.scaleBy(x: 2.0, y: 2.0)
            let nsCtx = NSGraphicsContext(cgContext: ctx, flipped: false)
            NSGraphicsContext.saveGraphicsState()
            NSGraphicsContext.current = nsCtx
            image.draw(in: NSRect(x: 0, y: 0, width: 18, height: 18))
            NSGraphicsContext.restoreGraphicsState()
            return pixels
        }

        let connectedPixels = renderRetinaRGBA(connected)
        let errorPixels = renderRetinaRGBA(error)
        let frame0Pixels = renderRetinaRGBA(connecting0)
        let frame2Pixels = renderRetinaRGBA(connecting2)

        // Center pixel (9.0, 9.0) -> (18, 18) sits inside the negative-space diagonal cut: alpha == 0
        let centerOffset = (18 * 36 + 18) * 4
        XCTAssertEqual(connectedPixels[centerOffset + 3], 0)
        XCTAssertEqual(errorPixels[centerOffset + 3], 0)

        // Upper-left shield body (x=6.0, y=12.5 -> top-down px col=12, row=11) should have
        // emerald green in connected and dark red in error.
        let bodyOffset = (11 * 36 + 12) * 4
        XCTAssertGreaterThan(connectedPixels[bodyOffset + 1], connectedPixels[bodyOffset + 0]) // G > R
        XCTAssertGreaterThan(connectedPixels[bodyOffset + 3], 200)
        XCTAssertGreaterThan(errorPixels[bodyOffset + 0], errorPixels[bodyOffset + 1]) // R > G
        XCTAssertGreaterThan(errorPixels[bodyOffset + 3], 200)

        // Connecting frames 0 and 2 must differ as the halves close together
        XCTAssertNotEqual(frame0Pixels, frame2Pixels)

        // Cached NSImage instances must be returned by identity per normalized state
        XCTAssertTrue(MenuBarShieldIcon.render(state: .connected) === connected)
        XCTAssertTrue(MenuBarShieldIcon.render(state: .disconnected) === disconnected)
        XCTAssertTrue(MenuBarShieldIcon.render(state: .connecting(frame: 99)) === connecting2)
        XCTAssertTrue(MenuBarShieldIcon.render(state: .connecting(frame: -3)) === connecting0)
    }

    // MARK: - Phase 3 Contract, Concurrency, and Release Safety Tests

    func testStatusJsonContractDecodesInSwiftSystemStatus() async throws {
        let activeJSON = """
        {
          "isProtectionOn": true, "pfActive": true, "utunActive": true, "coresAlive": true,
          "netwatchActive": true, "captivePauseActive": false, "pfEnabled": true,
          "pfRulesCount": 14, "pfBlockedPackets": 7,
          "xrayRunning": {"running": true, "pid": 201, "gid": "889", "user": "_nukero_proxy"},
          "upstream": {"engine": "xray", "running": true, "pid": 201, "user": "_nukero_proxy", "gid": "889", "lastHandshakeAgeSec": null},
          "singboxRunning": {"running": true, "pid": 202, "gid": 890, "user": "root"},
          "utunInterface": "utun99", "conflictingTunnels": [], "foreignSystemProxies": [],
          "conflictingDns": [], "dnsWarnings": [], "networkWarnings": [],
          "exitIp": null, "exitLocation": null, "relayIp": "203.0.113.10",
          "activeServerId": null, "activeServerName": null,
          "clashApiUrl": "127.0.0.1:9090", "clashApiSecret": null, "pauseUntil": null
        }
        """
        let activeStatus = try JSONDecoder().decode(SystemStatus.self, from: Data(activeJSON.utf8))
        XCTAssertTrue(activeStatus.isProtectionOn)
        XCTAssertEqual(activeStatus.pfActive, true)
        XCTAssertEqual(activeStatus.utunActive, true)
        XCTAssertEqual(activeStatus.coresAlive, true)
        XCTAssertEqual(activeStatus.netwatchActive, true)
        XCTAssertEqual(activeStatus.captivePauseActive, false)
        XCTAssertEqual(activeStatus.upstreamEngine, .xray)
        XCTAssertEqual(activeStatus.upstream?.running, true)
        XCTAssertNil(activeStatus.upstream?.handshakeDescription)

        // AmneziaWG engine: protection follows the AWG daemon although Xray is stopped.
        let awgJSON = """
        {
          "isProtectionOn": true, "pfActive": true, "utunActive": true, "coresAlive": true,
          "netwatchActive": true, "captivePauseActive": false, "pfEnabled": true,
          "pfRulesCount": 14, "pfBlockedPackets": 7,
          "xrayRunning": {"running": false, "pid": null, "gid": null, "user": null},
          "upstream": {"engine": "awg", "running": true, "pid": 301, "user": "_nukero_proxy", "gid": "nukero-proxy", "lastHandshakeAgeSec": 12},
          "singboxRunning": {"running": true, "pid": 202, "gid": 890, "user": "root"},
          "utunInterface": "utun99", "conflictingTunnels": [], "foreignSystemProxies": [],
          "conflictingDns": [], "dnsWarnings": [], "networkWarnings": [],
          "exitIp": null, "exitLocation": null, "relayIp": "203.0.113.10",
          "activeServerId": null, "activeServerName": null,
          "clashApiUrl": "127.0.0.1:9090", "clashApiSecret": null, "pauseUntil": null
        }
        """
        let awgStatus = try JSONDecoder().decode(SystemStatus.self, from: Data(awgJSON.utf8))
        XCTAssertTrue(awgStatus.isProtectionOn)
        XCTAssertEqual(awgStatus.coresAlive, true)
        XCTAssertFalse(awgStatus.xrayRunning.running)
        XCTAssertEqual(awgStatus.upstreamEngine, .amneziaWG)
        XCTAssertEqual(awgStatus.upstreamProcess.pid, 301)
        XCTAssertEqual(awgStatus.upstreamProcess.running, true)
        let age = try XCTUnwrap(awgStatus.upstream?.lastHandshakeAgeSec)
        XCTAssertTrue((12...20).contains(age), "handshake age \(age)")
        XCTAssertFalse(awgStatus.upstream?.isHandshakeStale ?? true)

        let pausedJSON = """
        {
          "isProtectionOn": false, "pfActive": true, "utunActive": false, "coresAlive": false,
          "netwatchActive": false, "captivePauseActive": true, "pfEnabled": true,
          "pfRulesCount": 5, "pfBlockedPackets": 0,
          "xrayRunning": {"running": false, "pid": null, "gid": null, "user": null},
          "upstream": {"engine": "xray", "running": false, "pid": null, "user": null, "gid": null, "lastHandshakeAgeSec": null},
          "singboxRunning": {"running": false, "pid": null, "gid": null, "user": null},
          "utunInterface": null, "conflictingTunnels": [], "foreignSystemProxies": [],
          "conflictingDns": [], "dnsWarnings": [], "networkWarnings": [],
          "exitIp": null, "exitLocation": null, "relayIp": "203.0.113.10",
          "activeServerId": null, "activeServerName": null,
          "clashApiUrl": "127.0.0.1:9090", "clashApiSecret": null, "pauseUntil": null
        }
        """
        let pausedStatus = try JSONDecoder().decode(SystemStatus.self, from: Data(pausedJSON.utf8))
        XCTAssertFalse(pausedStatus.isProtectionOn)
        XCTAssertNil(pausedStatus.pauseUntil)
        XCTAssertEqual(pausedStatus.netwatchActive, false)
        XCTAssertEqual(pausedStatus.captivePauseActive, true)

        // Verify NukeroViewModel maps expired pauseUntil + surviving pause_token to .off (NOT .tunnelRecovering)
        let mockCli = ClosureCLIExecutor { args, _, _ in
            if args.first == "status" {
                return CLIResult(exitCode: 1, stdout: pausedJSON, stderr: "")
            }
            return CLIResult(exitCode: 0, stdout: "", stderr: "")
        }
        let vm = await MainActor.run {
            NukeroViewModel(service: NukeroService(executor: mockCli), startBackgroundTasks: false)
        }
        await vm.refreshStatus(fast: true)
        await MainActor.run {
            XCTAssertEqual(vm.protectionState, .off)
            XCTAssertFalse(vm.isTunnelRecovering)
            XCTAssertEqual(vm.status.captivePauseActive, true)
        }
    }

    @MainActor
    func testRulesStoreApplyChangesUsesSnapshotWhenEditedMidFlight() async {
        let gate = AsyncGate()
        let appliedPayloads = LockedValue<[UserRules]>([])

        let mockCli = ClosureCLIExecutor { args, stdinData, _ in
            if args == ["rules", "apply", "--stdin"] {
                if let stdinData, let decoded = try? JSONDecoder().decode(UserRules.self, from: stdinData) {
                    appliedPayloads.value = appliedPayloads.value + [decoded]
                }
                await gate.wait()
                return CLIResult(exitCode: 0, stdout: "ok", stderr: "")
            }
            return CLIResult(exitCode: 0, stdout: "{}", stderr: "")
        }

        let store = RulesStore(
            service: NukeroService(executor: mockCli),
            onToast: { _, _ in },
            onRefreshStatus: {}
        )
        store.addDomain(input: "claude.ai", action: .proxy)
        let initialSnapshot = store.rules
        XCTAssertTrue(store.hasUnappliedChanges)

        let applyTask = Task {
            await store.applyChanges()
        }
        await gate.waitUntilArrived()

        // User adds another domain while rules apply --stdin is still running
        store.addDomain(input: "midflight.example.com", action: .direct)
        XCTAssertEqual(store.rules.domains.count, 2)

        await gate.open()
        await applyTask.value

        XCTAssertEqual(appliedPayloads.value.count, 1)
        XCTAssertEqual(appliedPayloads.value.first, initialSnapshot)
        XCTAssertEqual(store.lastAppliedRules, initialSnapshot)
        XCTAssertTrue(store.hasUnappliedChanges, "Mid-flight edits must remain marked as unapplied")

        // Second apply without mid-flight edits marks everything clean
        let secondSnapshot = store.rules
        await store.applyChanges()
        XCTAssertEqual(store.lastAppliedRules, secondSnapshot)
        XCTAssertFalse(store.hasUnappliedChanges)
    }

    @MainActor
    func testServerFailoverControllerActivateServerReentrancyGuard() async {
        let gate = AsyncGate()
        let tracker = LockedCounter()

        let mockCli = ClosureCLIExecutor { args, _, _ in
            if args == ["server", "activate", "--stdin"] {
                tracker.increment()
                await gate.wait()
                return CLIResult(exitCode: 0, stdout: "ok", stderr: "")
            }
            if args == ["server", "list", "--json"] {
                return CLIResult(exitCode: 0, stdout: "[]", stderr: "")
            }
            return CLIResult(exitCode: 0, stdout: "", stderr: "")
        }

        var epoch: UInt64 = 0
        let ctrl = ServerFailoverController(
            service: NukeroService(executor: mockCli),
            onToast: { _, _ in },
            onAdvanceEpoch: {
                epoch &+= 1
                return epoch
            },
            onCurrentEpoch: { epoch },
            onRefreshStatus: { _, _ in },
            onReloadRules: {},
            onNeedEnvSnapshot: {
                ServerFailoverController.EnvSnapshot(
                    isProtectionActive: true,
                    isTogglingPower: false,
                    isTogglingPause: false,
                    isUpdatingApp: false,
                    wakeGraceUntil: nil
                )
            }
        )

        let firstTask = Task { await ctrl.activateServer(id: "srv-1") }
        await gate.waitUntilArrived()
        XCTAssertEqual(ctrl.activatingServerId, "srv-1")
        XCTAssertEqual(epoch, 1)

        // Concurrent call (e.g. context menu + auto-failover) must be rejected without clobbering state or epoch
        let secondResult = await ctrl.activateServer(id: "srv-2")
        XCTAssertFalse(secondResult)
        XCTAssertEqual(ctrl.activatingServerId, "srv-1")
        XCTAssertEqual(epoch, 1)
        XCTAssertEqual(tracker.value, 1)

        await gate.open()
        let firstResult = await firstTask.value
        XCTAssertTrue(firstResult)
        XCTAssertNil(ctrl.activatingServerId)
    }

    @MainActor
    func testViewModelPreservesProtectionStateOnTransientErrorAndUsesRealStatusAfterTurnOn() async {
        let activeJson = """
        {
          "isProtectionOn": true,
          "pfActive": true,
          "utunActive": true,
          "coresAlive": true,
          "netwatchActive": true,
          "captivePauseActive": false,
          "pfEnabled": true,
          "pfRulesCount": 14,
          "pfBlockedPackets": 0,
          "xrayRunning": {"running": true, "pid": 100, "gid": "889", "user": "_nukero_proxy"},
          "singboxRunning": {"running": true, "pid": 101, "gid": 890, "user": "root"},
          "utunInterface": "utun99",
          "exitIp": "203.0.113.42"
        }
        """
        let recoveringJson = """
        {
          "isProtectionOn": false,
          "pfActive": true,
          "utunActive": false,
          "coresAlive": false,
          "netwatchActive": true,
          "captivePauseActive": false,
          "pfEnabled": true,
          "pfRulesCount": 14,
          "pfBlockedPackets": 0,
          "xrayRunning": {"running": false, "pid": null, "gid": null, "user": null},
          "singboxRunning": {"running": false, "pid": null, "gid": null, "user": null},
          "utunInterface": null
        }
        """

        let stateBox = LockedValue<String>(activeJson)
        let shouldFailStatus = LockedValue<Bool>(false)

        let mockCli = ClosureCLIExecutor { args, _, _ in
            if args.first == "status" {
                if shouldFailStatus.value {
                    return CLIResult(exitCode: -2, stdout: "", stderr: "Команда превысила таймаут (10с)")
                }
                return CLIResult(exitCode: 0, stdout: stateBox.value, stderr: "")
            }
            if args.first == "on" || args.first == "off" {
                return CLIResult(exitCode: 0, stdout: "ok", stderr: "")
            }
            return CLIResult(exitCode: 0, stdout: "", stderr: "")
        }

        let vm = NukeroViewModel(service: NukeroService(executor: mockCli), startBackgroundTasks: false)

        // 1. Refresh into active state, then trigger transient CLI error -> must NOT reset to .off
        await vm.refreshStatus(fast: false)
        XCTAssertEqual(vm.protectionState, .on(exitIP: .resolved("203.0.113.42")))

        shouldFailStatus.value = true
        await vm.refreshStatus(fast: true)
        XCTAssertEqual(vm.protectionState, .on(exitIP: .resolved("203.0.113.42")))
        XCTAssertNotNil(vm.statusError)

        // 2. Turn off cleanly, then turn on when backend reports PF armed + cores down -> .tunnelRecovering (not unconditional .on)
        shouldFailStatus.value = false
        stateBox.value = activeJson.replacingOccurrences(of: "\"isProtectionOn\": true", with: "\"isProtectionOn\": false")
            .replacingOccurrences(of: "\"pfEnabled\": true", with: "\"pfEnabled\": false")
            .replacingOccurrences(of: "\"pfRulesCount\": 14", with: "\"pfRulesCount\": 0")
        await vm.refreshStatus(fast: true)
        XCTAssertEqual(vm.protectionState, .off)

        stateBox.value = recoveringJson
        await vm.toggleProtection()
        XCTAssertEqual(vm.protectionState, .tunnelRecovering)
    }

    func testCLIExecutorNonBlockingPipesLargeOutputStdinAndTimeoutWithoutFDLeak() async throws {
        let shExec = CLIExecutor(executablePath: "/bin/sh", argumentsPrefix: ["-c"])

        // 1. Large stdout + stdin round-trip (> 200 KB crosses multiple pipe buffers)
        let largeInput = Data(repeating: UInt8(ascii: "A"), count: 220_000)
        let echoRes = await shExec.execute(arguments: ["cat"], stdinData: largeInput, timeout: 5.0)
        XCTAssertEqual(echoRes.exitCode, 0)
        XCTAssertEqual(echoRes.stdout.utf8.count, 220_000)

        // 2. Timeout when child ignores SIGTERM and holds stdout/stderr open
        func openFDCount() -> Int {
            let maxFD = Int(getdtablesize())
            var count = 0
            for fd in 0..<min(maxFD, 4096) {
                if fcntl(Int32(fd), F_GETFD) != -1 {
                    count += 1
                }
            }
            return count
        }

        let fdsBefore = openFDCount()
        let start = Date()
        for _ in 0..<3 {
            let res = await shExec.execute(
                arguments: ["trap '' TERM; printf 'partial-out'; sleep 1.2"],
                timeout: 0.12
            )
            XCTAssertEqual(res.exitCode, -2)
            XCTAssertTrue(res.stderr.contains("таймаут"))
        }
        let elapsed = Date().timeIntervalSince(start)
        // 3 sequential 0.12s timeouts must return in << 1.2s (not waiting for the 1.2s sleep!)
        XCTAssertLessThan(elapsed, 1.0)

        // Allow Foundation internal dispatch cleanup a brief moment, then verify pipe FDs did not leak
        try await Task.sleep(nanoseconds: 100_000_000)
        let fdsAfter = openFDCount()
        XCTAssertLessThanOrEqual(fdsAfter, fdsBefore + 2, "Expected no pipe FD leak across repeated CLI timeouts")
    }

    @MainActor
    func testGitHubReleaseReplaceAndRelaunchFailsGracefullyWithoutTerminating() throws {
        let stagedDir = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("nukero-staged-test-\(UUID().uuidString).app")
        try FileManager.default.createDirectory(at: stagedDir, withIntermediateDirectories: true)

        let updater = GitHubReleaseUpdater.shared
        updater.installStage = .relaunching

        let ok = updater.replaceAndRelaunch(
            stagedAppPath: stagedDir.path,
            nohupPath: "/nonexistent/nohup-binary",
            terminateOnSuccess: false
        )
        XCTAssertFalse(ok)
        XCTAssertFalse(FileManager.default.fileExists(atPath: stagedDir.path), "Staged bundle must be cleaned up on launch failure")
        if case .failed = updater.installStage {
            // expected
        } else {
            XCTFail("Expected installStage to become .failed, got \(updater.installStage)")
        }
        updater.installStage = .idle
    }

    // MARK: - Phase 4A Tests (P2-5 & P2-7)

    func testLaunchAtLoginManagerSerializesXMLPlistSafelyAndSurfacesErrors() throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("nukero-login-\(UUID().uuidString)")
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer {
            try? fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: tmpDir.path)
            try? fm.removeItem(at: tmpDir)
        }

        let plistURL = tmpDir.appendingPathComponent("com.nukero.app.plist")
        let trickyAppPath = "/Users/O'Brien & Co <Dev>/Nukero.app"
        let enabled = try LaunchAtLoginManager.shared.updateEnabled(true, plistURL: plistURL, appPath: trickyAppPath)
        XCTAssertTrue(enabled)
        XCTAssertTrue(LaunchAtLoginManager.shared.isEnabled(plistURL: plistURL))

        let rawData = try Data(contentsOf: plistURL)
        let parsed = try PropertyListSerialization.propertyList(from: rawData, options: [], format: nil) as? [String: Any]
        XCTAssertEqual(parsed?["Label"] as? String, "com.nukero.app")
        XCTAssertEqual(parsed?["ProgramArguments"] as? [String], ["/usr/bin/open", "-a", trickyAppPath])
        XCTAssertEqual(parsed?["RunAtLoad"] as? Bool, true)

        let disabled = try LaunchAtLoginManager.shared.updateEnabled(false, plistURL: plistURL)
        XCTAssertFalse(disabled)
        XCTAssertFalse(fm.fileExists(atPath: plistURL.path))

        // Disabling again when already absent must succeed cleanly (no-op)
        XCTAssertNoThrow(try LaunchAtLoginManager.shared.updateEnabled(false, plistURL: plistURL))

        // Read-only directory must throw instead of silently swallowing the error
        try fm.setAttributes([.posixPermissions: 0o555], ofItemAtPath: tmpDir.path)
        XCTAssertThrowsError(try LaunchAtLoginManager.shared.updateEnabled(true, plistURL: plistURL, appPath: trickyAppPath))
        XCTAssertNotNil(LaunchAtLoginManager.shared.lastError)
    }

    func testLocalRepoUpdaterEnforcesScriptTimeoutAndTerminatesProcess() async throws {
        let fm = FileManager.default
        let tmpDir = fm.temporaryDirectory.appendingPathComponent("nukero-updater-\(UUID().uuidString)")
        try fm.createDirectory(at: tmpDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tmpDir) }

        let scriptURL = tmpDir.appendingPathComponent("update.sh")
        let hungScript = """
        #!/bin/bash
        sleep 30
        """
        try hungScript.write(to: scriptURL, atomically: true, encoding: .utf8)
        try fm.setAttributes([.posixPermissions: 0o755], ofItemAtPath: scriptURL.path)

        let started = Date()
        do {
            _ = try await LocalRepoUpdater.shared.runUpdateScript(repoPath: tmpDir.path, timeout: 0.25)
            XCTFail("Expected hung update.sh to throw timeout error")
        } catch {
            let elapsed = Date().timeIntervalSince(started)
            XCTAssertLessThan(elapsed, 3.0)
            XCTAssertTrue(error.localizedDescription.contains("Превышено время ожидания"), "Unexpected error: \(error.localizedDescription)")
        }
    }

    func testUpdateLogIsPrivateRedactedAndReplaced() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("nukero-log-\(UUID().uuidString)")
        defer { try? FileManager.default.removeItem(at: dir) }
        let path = dir.appendingPathComponent("Nukero/update.log").path
        LocalRepoUpdater.saveUpdateLog("old run", path: path)
        LocalRepoUpdater.saveUpdateLog("[!] failed vless://00000000-0000-0000-0000-000000000000@example.com:443", path: path)
        let text = try String(contentsOfFile: path, encoding: .utf8)
        XCTAssertTrue(text.contains("[!] failed"))
        XCTAssertFalse(text.contains("old run"))
        XCTAssertFalse(text.contains("00000000-0000"))
        let mode = try FileManager.default.attributesOfItem(atPath: path)[.posixPermissions] as? Int
        XCTAssertEqual(mode, 0o600)
    }

    func testTrafficAggregatorAsyncAndBundledSpriteResource() async {
        XCTAssertNotNil(SakugaToggleSprites.spriteSheetURL(), "Bundled WebP sprite sheet must resolve via Bundle.module / Resources")

        let c1 = ClashConnection(
            id: "a1",
            metadata: ClashMetadata(network: "tcp", destinationIP: "203.0.113.10", destinationPort: "443", host: "openai.com", dnsMode: "normal", processPath: "/Applications/Cursor.app/Contents/MacOS/Cursor"),
            upload: 256,
            download: 1024,
            start: "2026-01-01T00:00:00Z",
            chains: ["xray-upstream"],
            rule: "DomainSuffix",
            rulePayload: "openai.com"
        )
        let res = await TrafficAggregator.aggregateAsync(connections: [c1], filter: .proxy, searchQuery: "openai")
        XCTAssertEqual(res.filtered.count, 1)
        XCTAssertEqual(res.grouped.count, 1)
        XCTAssertEqual(res.grouped[0].processName, "Cursor")
    }

    @MainActor
    func testPhase4BDomainRulesServerProtocolLanAllowAndNotificationSafety() async throws {
        // 1. Leading-dot TLD rules (.ru, .by, .su, .рф, .xn--p1ai) allowed; invalid leading-dot multi-label rejected
        XCTAssertTrue(NukeroViewModel.isValidDomainHost(".ru"))
        XCTAssertTrue(NukeroViewModel.isValidDomainHost(".by"))
        XCTAssertTrue(NukeroViewModel.isValidDomainHost(".su"))
        XCTAssertTrue(NukeroViewModel.isValidDomainHost(".рф"))
        XCTAssertTrue(NukeroViewModel.isValidDomainHost(".xn--p1ai"))
        XCTAssertFalse(NukeroViewModel.isValidDomainHost(".example.com"))
        XCTAssertFalse(NukeroViewModel.isValidDomainHost(".123"))
        XCTAssertFalse(NukeroViewModel.isValidDomainHost(".a"))

        // 2. Compound public suffixes in rootDomain
        XCTAssertNil(NukeroViewModel.rootDomain(from: ".ru"))
        XCTAssertNil(NukeroViewModel.rootDomain(from: "bbc.co.uk"))
        XCTAssertEqual(NukeroViewModel.rootDomain(from: "news.bbc.co.uk"), "bbc.co.uk")
        XCTAssertNil(NukeroViewModel.rootDomain(from: "example.org.ru"))
        XCTAssertEqual(NukeroViewModel.rootDomain(from: "sub.example.org.ru"), "example.org.ru")
        XCTAssertEqual(NukeroViewModel.rootDomain(from: "mail.ya.ru"), "ya.ru")

        // 3. ServerProfile protocol & TLS flags + VlessPreviewParser port & insecure/pin checks
        let trojanJson = """
        {
          "id": "srv-1",
          "name": "Trojan Edge",
          "protocol": "trojan",
          "host": "203.0.113.20",
          "port": 443,
          "transport": "tcp",
          "security": "tls",
          "tlsInsecureIgnored": true,
          "isActive": false
        }
        """
        let decodedSrv = try JSONDecoder().decode(ServerProfile.self, from: Data(trojanJson.utf8))
        XCTAssertEqual(decodedSrv.protocol.uppercased(), "TROJAN")
        XCTAssertTrue(decodedSrv.tlsInsecureIgnored)
        XCTAssertFalse(decodedSrv.tlsPinned)

        let previewRes = VlessPreviewParser.parse(
            uri: "vless://11111111-1111-4111-8111-111111111111@203.0.113.11:443?security=tls&allowInsecure=1#Warn"
        )
        if case .success(let parsed) = previewRes {
            XCTAssertTrue(parsed.insecureRequested)
            XCTAssertFalse(parsed.pinned)
            XCTAssertEqual(parsed.protocol, "vless")
        } else {
            XCTFail("Expected valid VLESS URI preview")
        }

        let badPortJson = #"{"outbounds":[{"protocol":"vmess","settings":{"vnext":[{"address":"203.0.113.10","port":70000}]}}]}"#
        if case .success = VlessPreviewParser.parse(uri: badPortJson) {
            XCTFail("Expected out-of-range port 70000 to be rejected")
        }

        // 4. LanAllowController.addHost returns false on CLI failure so UI fields stay intact
        let failingExec = ClosureCLIExecutor { _, _, _ in
            CLIResult(exitCode: 1, stdout: "", stderr: "apply failed")
        }
        let lanCtrl = LanAllowController(service: NukeroService(executor: failingExec), onToast: { _, _ in })
        let addedOnFail = await lanCtrl.addHost(ip: "192.168.1.50", label: "NAS")
        XCTAssertFalse(addedOnFail)

        // 5. Notification center guard never crashes under swift test / XCTest
        XCTAssertFalse(NukeroService.canUseUserNotificationCenter)
        NukeroService.shared.sendUserNotification(title: "Test", message: "Safe under XCTest")
    }
}

// MARK: - Test Concurrency Helpers

final class ClosureCLIExecutor: CLIExecuting, @unchecked Sendable {
    private let handler: @Sendable ([String], Data?, TimeInterval) async -> CLIResult

    init(_ handler: @escaping @Sendable ([String], Data?, TimeInterval) async -> CLIResult) {
        self.handler = handler
    }

    func execute(arguments: [String], stdinData: Data?, timeout: TimeInterval) async -> CLIResult {
        await handler(arguments, stdinData, timeout)
    }
}

actor AsyncGate {
    private var isOpen = false
    private var arrived = false
    private var waiters: [CheckedContinuation<Void, Never>] = []
    private var arrivalWaiters: [CheckedContinuation<Void, Never>] = []

    func wait() async {
        arrived = true
        for cont in arrivalWaiters {
            cont.resume()
        }
        arrivalWaiters.removeAll()

        if isOpen { return }
        await withCheckedContinuation { cont in
            waiters.append(cont)
        }
    }

    func waitUntilArrived() async {
        if arrived { return }
        await withCheckedContinuation { cont in
            arrivalWaiters.append(cont)
        }
    }

    func open() {
        isOpen = true
        let pending = waiters
        waiters.removeAll()
        for cont in pending {
            cont.resume()
        }
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }
}

final class LockedValue<T>: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: T

    init(_ initial: T) {
        self.storage = initial
    }

    var value: T {
        get {
            lock.lock()
            defer { lock.unlock() }
            return storage
        }
        set {
            lock.lock()
            storage = newValue
            lock.unlock()
        }
    }
}


// MARK: - AmneziaWG engine (phase 5)

final class AmneziaWGAppTests: XCTestCase {

    /// UI text is pinned to Russian (the source language) so the machine's language never matters.
    override class func setUp() {
        super.setUp()
        L10n.overrideForTesting("ru")
    }
    private func profile(_ id: String, protocol proto: String = "vless", transport: String = "tcp", security: String = "reality",
                         engine: String? = nil, isActive: Bool = false) -> ServerProfile {
        ServerProfile(id: id, name: id, protocol: proto, host: "203.0.113.\(abs(id.hashValue) % 200 + 1)", port: 443,
                      transport: transport, security: security, isActive: isActive, engine: engine)
    }

    // MARK: Status decoding

    func testStatusWithoutUpstreamKeepsXrayBehaviour() throws {
        let json = """
        {"isProtectionOn": true, "pfEnabled": true, "pfRulesCount": 1, "pfBlockedPackets": 0,
         "xrayRunning": {"running": true, "pid": 11, "gid": 889, "user": "_nukero_proxy"},
         "singboxRunning": {"running": true, "pid": 12}}
        """
        let status = try JSONDecoder().decode(SystemStatus.self, from: Data(json.utf8))
        XCTAssertNil(status.upstream)
        XCTAssertEqual(status.upstreamEngine, .xray)
        XCTAssertEqual(status.upstreamProcess, status.xrayRunning)
        XCTAssertEqual(status.upstreamProcess.gid, "889")
    }

    func testStatusWithAwgUpstreamDecodes() throws {
        let json = """
        {"isProtectionOn": true, "pfEnabled": true, "pfRulesCount": 1, "pfBlockedPackets": 0,
         "xrayRunning": {"running": false},
         "singboxRunning": {"running": true, "pid": 12},
         "upstream": {"engine": "awg", "running": true, "pid": 31, "user": "_nukero_proxy",
                      "gid": "nukero-proxy", "lastHandshakeAgeSec": 95}}
        """
        let status = try JSONDecoder().decode(SystemStatus.self, from: Data(json.utf8))
        XCTAssertEqual(status.upstreamEngine, .amneziaWG)
        XCTAssertEqual(status.upstreamProcess, DaemonProcessInfo(running: true, pid: 31, gid: "nukero-proxy", user: "_nukero_proxy"))
        XCTAssertEqual(status.upstream?.summary, "AmneziaWG · последнее рукопожатие 1 мин назад")
        XCTAssertFalse(status.upstream?.isHandshakeStale ?? true)
    }

    func testMalformedUpstreamBlockDoesNotBreakStatus() throws {
        let json = """
        {"isProtectionOn": false, "pfEnabled": false, "pfRulesCount": 0, "pfBlockedPackets": 0,
         "xrayRunning": {"running": false}, "singboxRunning": {"running": false},
         "upstream": "garbage"}
        """
        let status = try JSONDecoder().decode(SystemStatus.self, from: Data(json.utf8))
        XCTAssertNil(status.upstream)
        XCTAssertEqual(status.upstreamEngine, .xray)
    }

    func testHandshakeStaleness() {
        let bound = UpstreamEngineStatus.handshakeFreshSeconds
        XCTAssertFalse(UpstreamEngineStatus(engine: "awg", running: true, lastHandshakeAgeSec: bound).isHandshakeStale)
        XCTAssertTrue(UpstreamEngineStatus(engine: "awg", running: true, lastHandshakeAgeSec: bound + 1).isHandshakeStale)
        XCTAssertTrue(UpstreamEngineStatus(engine: "awg", running: true, lastHandshakeAgeSec: nil).isHandshakeStale)
        // A stopped daemon is reported by `running`, not as a stale session.
        XCTAssertFalse(UpstreamEngineStatus(engine: "awg", running: false).isHandshakeStale)
        XCTAssertFalse(UpstreamEngineStatus(engine: "xray", running: true).isHandshakeStale)
        XCTAssertNil(UpstreamEngineStatus(engine: "xray", running: true).handshakeDescription)
        XCTAssertEqual(UpstreamEngineStatus(engine: "awg", running: true).handshakeDescription, "рукопожатия ещё не было")
        XCTAssertEqual(UpstreamEngineStatus(engine: "future-engine", running: true).kind, .xray)
    }

    func testAgeFormatting() {
        XCTAssertEqual(VGFormatters.formatAgeAgo(seconds: -3), "только что")
        XCTAssertEqual(VGFormatters.formatAgeAgo(seconds: 12), "12 с назад")
        XCTAssertEqual(VGFormatters.formatAgeAgo(seconds: 60), "1 мин назад")
        XCTAssertEqual(VGFormatters.formatAgeAgo(seconds: 7300), "2 ч назад")
    }

    // MARK: Server models

    func testServerProfileDecodesEngineAndProtocolDisplay() throws {
        let json = """
        [{"id": "a", "name": "AWG", "protocol": "amneziawg", "host": "203.0.113.7", "port": 51820,
          "transport": "udp", "security": "awg", "allowInsecure": false, "isActive": true, "engine": "awg"},
         {"id": "b", "name": "Legacy", "protocol": "vless", "host": "example.com", "port": 443,
          "transport": "xhttp", "security": "tls"}]
        """
        let servers = try JSONDecoder().decode([ServerProfile].self, from: Data(json.utf8))
        XCTAssertTrue(servers[0].isAmneziaWG)
        XCTAssertEqual(servers[0].protocolDisplay, "AmneziaWG 3.1 · UDP")
        XCTAssertFalse(servers[1].isAmneziaWG)
        XCTAssertNil(servers[1].engine)
        XCTAssertEqual(servers[1].protocolDisplay, "VLESS · XHTTP/TLS")
    }

    func testProtocolDisplayVariants() {
        XCTAssertEqual(profile("r", transport: "tcp", security: "reality").protocolDisplay, "VLESS · Reality")
        XCTAssertEqual(profile("x", transport: "xhttp", security: "reality").protocolDisplay, "VLESS · XHTTP/Reality")
        XCTAssertEqual(profile("n", transport: "ws", security: "none").protocolDisplay, "VLESS · WS")
        // Protocol alone marks AmneziaWG even when an older backend sends no `engine`.
        XCTAssertTrue(profile("w", protocol: "amneziawg", transport: "udp", security: "awg").isAmneziaWG)
        XCTAssertEqual(profile("e", engine: "awg").engineKind, .amneziaWG)
    }

    func testImportFormatDetection() {
        XCTAssertEqual(ServerImportFormat.detect("  vless://00000000-0000-4000-8000-000000000000@example.com:443"), .vless)
        XCTAssertEqual(ServerImportFormat.detect("VPN://AAAA"), .amneziaKey)
        XCTAssertEqual(ServerImportFormat.detect("{\"outbounds\": []}"), .xrayJSON)
        XCTAssertEqual(ServerImportFormat.detect("# exported\n\n[Interface]\nAddress = 10.8.0.2/32"), .amneziaWGConf)
        XCTAssertEqual(ServerImportFormat.detect("Address = 10.8.0.2/32\n[Interface]"), .unknown)
        XCTAssertEqual(ServerImportFormat.detect("[Peer]\nEndpoint = 203.0.113.7:51820"), .unknown)
        XCTAssertEqual(ServerImportFormat.detect("trojan://x@example.com:443"), .trojan)
        XCTAssertEqual(ServerImportFormat.detect(" VMESS://eyJ2IjoiMiJ9"), .vmess)
        XCTAssertEqual(ServerImportFormat.detect("ss://YWVzLTI1Ni1nY206cA@203.0.113.1:8388"), .shadowsocks)
        XCTAssertEqual(ServerImportFormat.detect("hysteria2://x@example.com:443"), .hysteria2)
        XCTAssertEqual(ServerImportFormat.detect("ftp://example.com/file"), .unknown)
        XCTAssertEqual(ServerImportFormat.detect(""), .unknown)
    }

    func testAwgConfPreviewReadsOnlyPeerEndpoint() {
        let conf = """
        [Interface]
        PrivateKey = AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=
        Address = 10.8.0.2/32
        Endpoint = 198.51.100.9:1

        [Peer]
        PublicKey = BBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBBB=
        AllowedIPs = 0.0.0.0/0
        Endpoint = vpn.example.com:51820
        """
        XCTAssertEqual(AmneziaWGConfPreview.parse(conf), AmneziaWGConfPreview(host: "vpn.example.com", port: 51820))
        XCTAssertTrue(ServerImportFormat.isSubmittable(conf))

        let noPeer = "[Interface]\nAddress = 10.8.0.2/32"
        XCTAssertNil(AmneziaWGConfPreview.parse(noPeer))
        XCTAssertFalse(ServerImportFormat.isSubmittable(noPeer))
        XCTAssertNil(AmneziaWGConfPreview.parse("[Interface]\n[Peer]\nEndpoint = 203.0.113.7:70000"))
    }

    func testSubmittableRules() {
        XCTAssertTrue(ServerImportFormat.isSubmittable("vpn://AAAA"))
        XCTAssertFalse(ServerImportFormat.isSubmittable("vpn://"))
        XCTAssertFalse(ServerImportFormat.isSubmittable("vless://not-a-uuid@example.com:443"))
        XCTAssertFalse(ServerImportFormat.isSubmittable("hello"))
        XCTAssertTrue(ServerImportFormat.isSubmittable("trojan://p@203.0.113.1:443"))
        XCTAssertTrue(ServerImportFormat.isSubmittable("ss://YWVzLTI1Ni1nY206cEAyMDMuMC4xMTMuMTo4Mzg4"))
        XCTAssertFalse(ServerImportFormat.isSubmittable("vmess://"))
        XCTAssertFalse(ServerImportFormat.isSubmittable("trojan://p@203.0.113.1 :443"))
    }

    func testWireGuardIsServedByTheAmneziaEngine() {
        let wg = profile("g", protocol: "wireguard", transport: "udp", security: "awg")
        XCTAssertEqual(wg.engineKind, .amneziaWG)
        XCTAssertEqual(wg.protocolDisplay, "WireGuard · UDP")
        XCTAssertEqual(profile("a", protocol: "amneziawg", transport: "udp", security: "awg").protocolDisplay, "AmneziaWG 3.1 · UDP")
        XCTAssertEqual(profile("t", protocol: "trojan", transport: "ws", security: "tls").protocolDisplay, "Trojan · WS/TLS")
        XCTAssertEqual(profile("s", protocol: "shadowsocks", transport: "tcp", security: "none").protocolDisplay, "Shadowsocks · TCP")
        XCTAssertEqual(profile("v", protocol: "vmess", transport: "grpc", security: "tls").protocolDisplay, "VMess · gRPC/TLS")
    }

    func testPlainWireGuardDetectionReadsOnlyKeyNames() {
        let plain = "[Interface]\nPrivateKey = AAAA\nAddress = 10.9.0.2/32\nJc = 0\n\n[Peer]\nEndpoint = 203.0.113.8:51820"
        XCTAssertTrue(AmneziaWGConfPreview.isPlainWireGuard(plain))
        for line in ["Jc = 4", "H1 = 1234", "I1 = <b 0x01>", "HeaderProtectionKey = AAAA"] {
            let awg = plain.replacingOccurrences(of: "Jc = 0", with: line)
            XCTAssertFalse(AmneziaWGConfPreview.isPlainWireGuard(awg), line)
        }
        // Keys under [Peer] are not interface obfuscation.
        XCTAssertTrue(AmneziaWGConfPreview.isPlainWireGuard(plain + "\nJc = 4"))
    }

    func testReadConfigFileRejectsOversizedAndNonUTF8() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString, isDirectory: true)
        try FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: dir) }

        let ok = dir.appendingPathComponent("client.conf")
        try Data("[Interface]\n".utf8).write(to: ok)
        XCTAssertEqual(try ServerConfigInputField.readConfigFile(ok).get(), "[Interface]\n")

        let big = dir.appendingPathComponent("big.conf")
        try Data(count: ServerImportFormat.maxInputBytes + 1).write(to: big)
        guard case .failure = ServerConfigInputField.readConfigFile(big) else {
            return XCTFail("oversized file must be rejected")
        }

        let binary = dir.appendingPathComponent("bin.conf")
        try Data([0xFF, 0xFE, 0xFD]).write(to: binary)
        guard case .failure = ServerConfigInputField.readConfigFile(binary) else {
            return XCTFail("non-UTF-8 file must be rejected")
        }
    }

    // MARK: Service

    func testImportServerUsesGenericImportCommand() async throws {
        let calls = LockedValue<[[String]]>([])
        let received = LockedValue<Data?>(nil)
        let cli = ClosureCLIExecutor { args, stdin, _ in
            calls.value = calls.value + [args]
            received.value = stdin
            let out = """
            {"status": "ok", "detectedFormat": "awg-conf",
             "server": {"id": "n1", "name": "Home", "protocol": "amneziawg", "host": "203.0.113.7", "port": 51820,
                        "transport": "udp", "security": "awg", "allowInsecure": false, "isActive": false, "engine": "awg"}}
            """
            return CLIResult(exitCode: 0, stdout: out, stderr: "")
        }
        let service = NukeroService(executor: cli)
        let response = try await service.importServer(text: "  [Interface]\nAddress = 10.8.0.2/32\n  ")
        XCTAssertEqual(calls.value, [["server", "import", "--stdin"]])
        XCTAssertEqual(received.value.map { String(decoding: $0, as: UTF8.self) }, "[Interface]\nAddress = 10.8.0.2/32")
        XCTAssertEqual(response.detectedFormat, "awg-conf")
        XCTAssertEqual(response.server?.isAmneziaWG, true)

        // The VLESS-only entry point now goes through the same command.
        _ = try await service.importVless(uriText: "vless://x")
        XCTAssertEqual(calls.value.last, ["server", "import", "--stdin"])
    }

    func testImportServerReportsOutdatedBackend() async {
        for stderr in [
            "usage: nukero server ... error: argument server_command: invalid choice: 'import' (choose from 'list', 'import-vless')",
            "sudo: a password is required",
        ] {
            let cli = ClosureCLIExecutor { _, _, _ in CLIResult(exitCode: 1, stdout: "", stderr: stderr) }
            do {
                _ = try await NukeroService(executor: cli).importServer(text: "vpn://AAAA")
                XCTFail("expected failure")
            } catch let error as NukeroError {
                guard case .backendOutdated = error else { return XCTFail("got \(error)") }
                XCTAssertTrue(error.localizedDescription.contains("Обновите"))
            } catch {
                XCTFail("unexpected \(error)")
            }
        }

        // An ordinary backend error is shown as is, not as an update prompt.
        let cli = ClosureCLIExecutor { _, _, _ in
            CLIResult(exitCode: 1, stdout: "", stderr: #"{"status": "error", "message": "AmneziaWG config: missing key PrivateKey"}"#)
        }
        do {
            _ = try await NukeroService(executor: cli).importServer(text: "[Interface]")
            XCTFail("expected failure")
        } catch let error as NukeroError {
            if case .backendOutdated = error { XCTFail("not an outdated backend") }
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testImportServerRejectsEmptyAndOversizedInputWithoutCallingBackend() async {
        let calls = LockedValue<Int>(0)
        let cli = ClosureCLIExecutor { _, _, _ in
            calls.value = calls.value + 1
            return CLIResult(exitCode: 0, stdout: "", stderr: "")
        }
        let service = NukeroService(executor: cli)
        for text in ["   \n", String(repeating: "a", count: ServerImportFormat.maxInputBytes + 1)] {
            do {
                _ = try await service.importServer(text: text)
                XCTFail("expected failure")
            } catch {}
        }
        XCTAssertEqual(calls.value, 0)
    }

    func testReplaceServerConfigSendsIdAndConfig() async throws {
        let received = LockedValue<Data?>(nil)
        let args = LockedValue<[String]>([])
        let cli = ClosureCLIExecutor { a, stdin, _ in
            args.value = a
            received.value = stdin
            return CLIResult(exitCode: 0, stdout: #"{"status": "ok", "serverId": "s1", "detectedFormat": "amnezia-key", "activated": true}"#, stderr: "")
        }
        let response = try await NukeroService(executor: cli).replaceServerConfig(id: " s1 ", text: "vpn://AAAA\n")
        XCTAssertEqual(args.value, ["server", "update", "--stdin"])
        let payload = try XCTUnwrap(received.value)
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: payload) as? [String: String])
        XCTAssertEqual(object, ["id": "s1", "config": "vpn://AAAA"])
        XCTAssertEqual(response.activated, true)
    }

    func testReplaceServerConfigTreatsAnswerWithoutServerIdAsOutdatedBackend() async {
        let cli = ClosureCLIExecutor { _, _, _ in
            CLIResult(exitCode: 0, stdout: "Server updated", stderr: "")
        }
        do {
            _ = try await NukeroService(executor: cli).replaceServerConfig(id: "s1", text: "vpn://AAAA")
            XCTFail("expected failure")
        } catch let error as NukeroError {
            guard case .backendOutdated = error else { return XCTFail("got \(error)") }
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    // MARK: Active server switched outside the app

    func testServerListIsStaleWhenBackendReportsAnotherActiveServer() {
        XCTAssertTrue(NukeroViewModel.isServerListStale(statusActiveId: "us", listedActiveId: "awg"))
        XCTAssertTrue(NukeroViewModel.isServerListStale(statusActiveId: "us", listedActiveId: nil))
        XCTAssertFalse(NukeroViewModel.isServerListStale(statusActiveId: "us", listedActiveId: "us"))
        XCTAssertFalse(NukeroViewModel.isServerListStale(statusActiveId: nil, listedActiveId: "awg"))
        XCTAssertFalse(NukeroViewModel.isServerListStale(statusActiveId: "", listedActiveId: "awg"))
    }

    // MARK: Exit IP in the menu bar

    private func menuStatus(on: Bool, server: String?, ip: String?) throws -> SystemStatus {
        var object: [String: Any] = [
            "isProtectionOn": on, "pfEnabled": on, "pfRulesCount": on ? 10 : 0, "pfBlockedPackets": 0,
            "xrayRunning": ["running": on], "singboxRunning": ["running": on],
        ]
        if let server { object["activeServerId"] = server }
        if let ip { object["exitIp"] = ip }
        return try JSONDecoder().decode(SystemStatus.self, from: JSONSerialization.data(withJSONObject: object))
    }

    func testExitIPIsKeptOnlyForTheSameRunningServer() throws {
        let known = try menuStatus(on: true, server: "awg", ip: "203.0.113.5")
        XCTAssertTrue(NukeroViewModel.shouldKeepExitIP(previous: known, new: try menuStatus(on: true, server: "awg", ip: nil)),
                      "a fast status or a timed-out lookup does not blank a known exit")
        XCTAssertFalse(NukeroViewModel.shouldKeepExitIP(previous: known, new: try menuStatus(on: true, server: "xray", ip: nil)),
                       "after a failover the old exit IP belongs to the previous server")
        XCTAssertFalse(NukeroViewModel.shouldKeepExitIP(previous: known, new: try menuStatus(on: false, server: "awg", ip: nil)))
        XCTAssertFalse(NukeroViewModel.shouldKeepExitIP(previous: known, new: try menuStatus(on: true, server: "awg", ip: "203.0.113.9")))
        XCTAssertFalse(NukeroViewModel.shouldKeepExitIP(previous: try menuStatus(on: true, server: "awg", ip: nil),
                                                          new: try menuStatus(on: true, server: "awg", ip: nil)))
    }

    func testExitIPRetriesBackOff() {
        XCTAssertEqual(NukeroViewModel.exitIPRetryDelays.first, 0, "the first lookup runs at once")
        XCTAssertEqual(NukeroViewModel.exitIPRetryDelays, NukeroViewModel.exitIPRetryDelays.sorted())
        XCTAssertLessThanOrEqual(NukeroViewModel.exitIPRetryDelays.count, 5, "bounded: no endless lookups")
    }

    func testExitLocationSplitsOffTheProvider() {
        let split = NukeroViewModel.splitExitLocation("Frankfurt am Main, DE (AS56971 Cgi Global Limited)")
        XCTAssertEqual(split?.place, "Frankfurt am Main, DE")
        XCTAssertEqual(split?.org, "AS56971 Cgi Global Limited")
        XCTAssertEqual(NukeroViewModel.splitExitLocation("DE ()")?.place, "DE")
        XCTAssertNil(NukeroViewModel.splitExitLocation("DE ()")?.org)
        XCTAssertEqual(NukeroViewModel.splitExitLocation("Amsterdam, NL")?.place, "Amsterdam, NL")
        XCTAssertNil(NukeroViewModel.splitExitLocation("  "))
        XCTAssertNil(NukeroViewModel.splitExitLocation(nil))
    }

    // MARK: Server names

    func testNormalizedNameMirrorsBackendRules() {
        XCTAssertEqual(ServerProfile.normalizedName("  🇩🇪 Германия · свой (AmneziaWG) "), "🇩🇪 Германия · свой (AmneziaWG)")
        XCTAssertNil(ServerProfile.normalizedName("   "))
        XCTAssertNil(ServerProfile.normalizedName("a\nb"))
        XCTAssertNil(ServerProfile.normalizedName("a\u{2028}b"))
        XCTAssertNil(ServerProfile.normalizedName("a\u{0}b"))
        let flag = "🇩🇪" // two scalars, like two code points in the backend
        XCTAssertNotNil(ServerProfile.normalizedName(String(repeating: flag, count: ServerProfile.nameMaxScalars / 2)))
        XCTAssertNil(ServerProfile.normalizedName(String(repeating: flag, count: ServerProfile.nameMaxScalars / 2) + "x"))
        XCTAssertNotNil(ServerProfile.normalizedName("👨‍👩‍👧 Семья"), "zero-width joiners are allowed, as in the backend")
    }

    func testRenameServerSendsIdAndName() async throws {
        let received = LockedValue<Data?>(nil)
        let args = LockedValue<[String]>([])
        let cli = ClosureCLIExecutor { a, stdin, _ in
            args.value = a
            received.value = stdin
            return CLIResult(exitCode: 0, stdout: #"{"status": "ok", "serverId": "s1", "name": "Дом"}"#, stderr: "")
        }
        let response = try await NukeroService(executor: cli).renameServer(id: " s1 ", name: " Дом ")
        XCTAssertEqual(args.value, ["server", "update", "--stdin"])
        let object = try XCTUnwrap(JSONSerialization.jsonObject(with: XCTUnwrap(received.value)) as? [String: String])
        XCTAssertEqual(object, ["id": "s1", "name": "Дом"])
        XCTAssertEqual(response.name, "Дом")
    }

    func testRenameServerRejectsInvalidNameLocally() async {
        let calls = LockedValue<Int>(0)
        let cli = ClosureCLIExecutor { _, _, _ in
            calls.value += 1
            return CLIResult(exitCode: 0, stdout: "", stderr: "")
        }
        do {
            _ = try await NukeroService(executor: cli).renameServer(id: "s1", name: "a\nb")
            XCTFail("expected failure")
        } catch let error as NukeroError {
            guard case .invalidConfig = error else { return XCTFail("got \(error)") }
        } catch {
            XCTFail("unexpected \(error)")
        }
        XCTAssertEqual(calls.value, 0)
    }

    func testRenameOnOldBackendIsOutdated() async {
        let cli = ClosureCLIExecutor { _, _, _ in
            CLIResult(exitCode: 1, stdout: "", stderr: #"{"status": "error", "message": "Could not find a valid proxy outbound (vless/vmess/trojan/shadowsocks)"}"#)
        }
        do {
            _ = try await NukeroService(executor: cli).renameServer(id: "s1", name: "Дом")
            XCTFail("expected failure")
        } catch let error as NukeroError {
            guard case .backendOutdated = error else { return XCTFail("got \(error)") }
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    func testImportWithNameSendsEnvelopeAndWithoutNameSendsText() async throws {
        let received = LockedValue<[Data]>([])
        let cli = ClosureCLIExecutor { _, stdin, _ in
            received.value.append(stdin ?? Data())
            return CLIResult(exitCode: 0, stdout: #"{"status": "ok", "server": {"id": "n", "name": "Дом", "protocol": "amneziawg", "host": "203.0.113.7", "port": 443, "transport": "udp", "security": "awg"}}"#, stderr: "")
        }
        let service = NukeroService(executor: cli)
        _ = try await service.importServer(text: " [Interface]\nAddress = 10.8.0.2/32 ", name: " Дом ")
        _ = try await service.importServer(text: "[Interface]", name: "   ")
        let envelope = try XCTUnwrap(JSONSerialization.jsonObject(with: received.value[0]) as? [String: String])
        XCTAssertEqual(envelope, ["config": "[Interface]\nAddress = 10.8.0.2/32", "name": "Дом"])
        XCTAssertEqual(String(decoding: received.value[1], as: UTF8.self), "[Interface]")
    }

    func testNamedImportOnOldBackendIsOutdated() async {
        let cli = ClosureCLIExecutor { _, _, _ in
            CLIResult(exitCode: 1, stdout: "", stderr: #"{"status": "error", "message": "Failed to parse server configuration: Could not find a valid proxy outbound (vless/vmess/trojan/shadowsocks)"}"#)
        }
        do {
            _ = try await NukeroService(executor: cli).importServer(text: "[Interface]", name: "Дом")
            XCTFail("expected failure")
        } catch let error as NukeroError {
            guard case .backendOutdated = error else { return XCTFail("got \(error)") }
        } catch {
            XCTFail("unexpected \(error)")
        }
    }

    // MARK: Failover (owned by nukero-netwatch; the app shows it and changes the setting)

    func testStatusDecodesTheFailoverBlock() throws {
        let json = """
        {
          "isProtectionOn": true, "pfEnabled": true, "pfRulesCount": 14, "pfBlockedPackets": 0,
          "xrayRunning": {"running": true, "pid": 1, "gid": 889, "user": "_nukero_proxy"},
          "singboxRunning": {"running": true, "pid": 2, "gid": 890, "user": "root"},
          "failover": {
            "enabled": true,
            "state": {
              "phase": "cooldown", "updatedAt": 1700000000, "lastProbeOk": false, "latencyMs": null,
              "consecutiveFailures": 5, "cooldownUntil": 4102444800, "nextFailbackAt": null,
              "activeServerId": "xray-de", "preferredServerId": "awg-de", "message": null,
              "lastSwitch": {"reason": "failover", "at": 1699999990, "fromServerId": "awg-de", "toServerId": "xray-de"}
            }
          }
        }
        """
        let status = try JSONDecoder().decode(SystemStatus.self, from: Data(json.utf8))
        let failover = try XCTUnwrap(status.failover)
        XCTAssertTrue(failover.enabled)
        XCTAssertEqual(failover.phase, .cooldown)
        XCTAssertNotNil(failover.cooldownEnd(now: Date(timeIntervalSince1970: 1_700_000_000)))
        XCTAssertTrue(failover.isOnFallback)
        XCTAssertFalse(failover.isActing)
        XCTAssertEqual(failover.state?.lastSwitch?.toServerId, "xray-de")
    }

    func testStatusWithoutFailoverBlockMeansAnOldBackend() throws {
        let json = """
        {"isProtectionOn": false, "pfEnabled": false, "pfRulesCount": 0, "pfBlockedPackets": 0,
         "xrayRunning": {"running": false}, "singboxRunning": {"running": false}}
        """
        XCTAssertNil(try JSONDecoder().decode(SystemStatus.self, from: Data(json.utf8)).failover)
        let garbled = json.replacingOccurrences(of: "\"isProtectionOn\": false,", with: "\"isProtectionOn\": false, \"failover\": 7,")
        XCTAssertNil(try JSONDecoder().decode(SystemStatus.self, from: Data(garbled.utf8)).failover,
                     "a malformed block never breaks the whole status")
    }

    func testFailoverStatusDecodesBackupOrder() throws {
        let legacy = try JSONDecoder().decode(FailoverStatus.self, from: Data("{\"enabled\": true, \"state\": null}".utf8))
        XCTAssertNil(legacy.order, "a backend before the setting means automatic order")
        XCTAssertEqual(legacy.excluded, [])

        let auto = try JSONDecoder().decode(FailoverStatus.self, from: Data(
            "{\"enabled\": true, \"failback\": true, \"state\": null, \"order\": null, \"excluded\": [\"c\"]}".utf8))
        XCTAssertNil(auto.order)
        XCTAssertEqual(auto.excluded, ["c"])

        let ordered = try JSONDecoder().decode(FailoverStatus.self, from: Data(
            "{\"enabled\": false, \"state\": null, \"order\": [\"b\", \"a\"], \"excluded\": []}".utf8))
        XCTAssertEqual(ordered.order, ["b", "a"])
        XCTAssertEqual(ordered, FailoverStatus(enabled: false, state: nil, order: ["b", "a"]))
        let roundTrip = try JSONDecoder().decode(FailoverStatus.self, from: JSONEncoder().encode(ordered))
        XCTAssertEqual(roundTrip, ordered)
    }

    func testFailoverCooldownEndsOnlyInCooldownAndInTheFuture() {
        let now = Date(timeIntervalSince1970: 1_000)
        let cooling = FailoverStatus(enabled: true, state: .init(phase: "cooldown", cooldownUntil: 1_060))
        XCTAssertEqual(cooling.cooldownEnd(now: now), Date(timeIntervalSince1970: 1_060))
        XCTAssertNil(cooling.cooldownEnd(now: Date(timeIntervalSince1970: 1_061)))
        let healthy = FailoverStatus(enabled: true, state: .init(phase: "healthy", cooldownUntil: 1_060))
        XCTAssertNil(healthy.cooldownEnd(now: now))
    }

    func testSwitchAnnouncementOnlyForNews() {
        let now = Date(timeIntervalSince1970: 10_000)
        let fresh = FailoverStatus.Switch(reason: "failover", at: 9_900, fromServerId: "a", toServerId: "b")
        let old = FailoverStatus.Switch(reason: "failover", at: 1_000, fromServerId: "a", toServerId: "b")
        XCTAssertTrue(ServerFailoverController.shouldAnnounce(fresh, lastAnnouncedAt: nil, now: now))
        XCTAssertFalse(ServerFailoverController.shouldAnnounce(old, lastAnnouncedAt: nil, now: now),
                       "a switch from long ago is history on first launch")
        XCTAssertFalse(ServerFailoverController.shouldAnnounce(fresh, lastAnnouncedAt: 9_900, now: now))
        XCTAssertTrue(ServerFailoverController.shouldAnnounce(fresh, lastAnnouncedAt: 9_000, now: now))
        XCTAssertFalse(ServerFailoverController.shouldAnnounce(nil, lastAnnouncedAt: nil, now: now))
    }

    func testSwitchMessageNamesBothServers() {
        let awg = ServerProfile(id: "awg-de", name: "Германия AWG", protocol: "amneziawg", host: "203.0.113.5", port: 443,
                                transport: "udp", security: "awg", isActive: false, engine: "awg")
        let xray = ServerProfile(id: "xray-de", name: "Германия Xray", protocol: "vless", host: "203.0.113.6", port: 443,
                                 transport: "tcp", security: "reality", isActive: true, engine: nil)
        let failover = FailoverStatus.Switch(reason: "failover", at: 1, fromServerId: "awg-de", toServerId: "xray-de")
        XCTAssertEqual(ServerFailoverController.switchMessage(failover, servers: [awg, xray]),
                       "Сервер «Германия AWG» не отвечал — защита переключена на «Германия Xray»")
        let back = FailoverStatus.Switch(reason: "failback", at: 2, fromServerId: "xray-de", toServerId: "awg-de")
        XCTAssertEqual(ServerFailoverController.switchNotification(failover).title, "VPN перешёл на резервный сервер")
        XCTAssertEqual(ServerFailoverController.switchNotification(back).title, "VPN снова на основном сервере")
        XCTAssertTrue(ServerFailoverController.switchMessage(back, servers: [awg, xray]).contains("«Германия AWG»"))
        XCTAssertTrue(ServerFailoverController.switchMessage(back, servers: []).contains("другой сервер"))
    }

    @MainActor
    func testToggleStoresTheSettingInTheBackend() async {
        let calls = LockedValue<[[String]]>([])
        let mockCli = ClosureCLIExecutor { args, _, _ in
            calls.value = calls.value + [args]
            return CLIResult(exitCode: 0, stdout: "{\"status\": \"ok\"}", stderr: "")
        }
        var refreshed = 0
        let ctrl = ServerFailoverController(
            service: NukeroService(executor: mockCli),
            onToast: { _, _ in },
            onAdvanceEpoch: { 0 },
            onCurrentEpoch: { 0 },
            onRefreshStatus: { _, _ in refreshed += 1 },
            onReloadRules: {},
            onNeedEnvSnapshot: {
                ServerFailoverController.EnvSnapshot(isProtectionActive: true, isTogglingPower: false,
                                                     isTogglingPause: false, isUpdatingApp: false, wakeGraceUntil: nil)
            }
        )
        XCTAssertFalse(ctrl.isFailoverAvailable)
        UserDefaults.standard.removeObject(forKey: ServerFailoverController.legacyAutoFailoverKey)
        ctrl.applyBackendFailover(FailoverStatus(enabled: true, state: nil))
        XCTAssertTrue(ctrl.isFailoverAvailable)
        XCTAssertTrue(ctrl.autoFailoverEnabled)
        await ctrl.setAutoFailover(false)
        XCTAssertEqual(calls.value, [["failover", "off"]])
        XCTAssertEqual(refreshed, 1)
    }

    func testTrafficRouteDetailNamesEngine() {
        let meta = ClashMetadata(network: "tcp", destinationIP: "203.0.113.5", destinationPort: "443", host: "example.com", processPath: "")
        let proxied = ClashConnection(id: "1", metadata: meta, upload: 1, download: 2, start: "2026-12-12T00:00:00Z", chains: ["xray-upstream"])
        XCTAssertEqual(proxied.routeDetail(engine: .amneziaWG), "Через VPN-туннель (AmneziaWG)")
        XCTAssertEqual(proxied.routeDetail(engine: .xray), "Через VPN-туннель (Xray)")
        let direct = ClashConnection(id: "2", metadata: meta, upload: 1, download: 2, start: "2026-12-12T00:00:00Z", chains: ["direct"])
        XCTAssertEqual(direct.routeDetail(engine: .amneziaWG), "Прямой выход (Direct / LAN)")
    }

    func testDiagnosticsLogsDecodeWithAndWithoutAwg() throws {
        let old = #"{"singbox": "", "xray": "", "pf": ""}"#
        XCTAssertNil(try JSONDecoder().decode(DiagnosticsLogsContent.self, from: Data(old.utf8)).awg)
        let new = #"{"singbox": "", "xray": "", "pf": "", "awg": "handshake ok"}"#
        XCTAssertEqual(try JSONDecoder().decode(DiagnosticsLogsContent.self, from: Data(new.utf8)).awg, "handshake ok")
    }

    func testPrivilegedBackendTransportFactoryAndInjection() {
        struct StubXPCTransport: PrivilegedBackendTransport {
            var transportKind: PrivilegedBackendTransportKind { .xpcHelper }
            func execute(arguments: [String], stdinData: Data?, timeout: TimeInterval) async -> CLIResult {
                CLIResult(exitCode: 0, stdout: "", stderr: "")
            }
        }

        let defaultTransport = PrivilegedBackendTransportFactory.makeDefault()
        XCTAssertEqual(defaultTransport.transportKind, .sudoCLI)
        XCTAssertTrue(defaultTransport is SudoCLIExecutor)

        let defaultService = NukeroService()
        XCTAssertEqual(defaultService.transportKind, .sudoCLI)

        let xpcService = NukeroService(executor: StubXPCTransport())
        XCTAssertEqual(xpcService.transportKind, .xpcHelper)
    }
}
