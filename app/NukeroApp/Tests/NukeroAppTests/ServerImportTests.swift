import XCTest
@testable import NukeroApp

extension NukeroAppTests {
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
}

extension AmneziaWGAppTests {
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
}
